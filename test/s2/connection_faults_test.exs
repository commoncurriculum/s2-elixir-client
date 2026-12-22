defmodule S2.ConnectionFaultsTest do
  use S2.DataPlaneCase, async: false

  alias S2.ProxyHelper

  @moduletag :proxy

  setup do
    endpoint = ProxyHelper.setup_proxy!()
    on_exit(&ProxyHelper.remove_all_toxics!/0)
    %{endpoint: endpoint}
  end

  # A resent batch may be in the stream twice, but a listener reads on from
  # after its last record, so it gets each copy once, in stream order.
  defp assert_each_once_in_order(records, count) do
    assert records |> bodies() |> Enum.uniq() == Enum.map(1..count, &"#{&1}")
    assert Enum.map(records, & &1.seq_num) == Enum.to_list(1..length(records))
  end

  defp listened_all(listener, count, received \\ []) do
    if length(Enum.uniq_by(received, & &1.body)) >= count,
      do: received,
      else: listened_all(listener, count, received ++ listened(listener, 1))
  end

  test "a reset connection resends unacknowledged appends and reopens listeners after the last record",
       %{basin: basin, endpoint: endpoint} do
    name = start_client(basin, basin_endpoint: endpoint, pool_size: 1)
    stream = unique_stream_name()
    {:ok, _ack} = S2.append(name, stream, [record("0")])
    {:ok, listener} = S2.listen(name, stream, from: 0)
    assert [%{body: "0"}] = listened(listener, 1)

    writer =
      Task.async(fn ->
        Enum.map(1..200, fn number -> S2.append(name, stream, [record("#{number}")]) end)
      end)

    log =
      capture_log(fn ->
        Process.sleep(100)
        ProxyHelper.add_toxic!(:reset_peer, timeout: 0)
        Process.sleep(300)
        ProxyHelper.remove_all_toxics!()
        assert Enum.all?(Task.await(writer, 30_000), &match?({:ok, _ack}, &1))
      end)

    assert log =~ "S2 connection lost"
    assert_each_once_in_order(listened_all(listener, 200), 200)
  end

  test "an idle connection the server closes is made again before the next call",
       %{basin: basin, endpoint: endpoint} do
    name = start_client(basin, basin_endpoint: endpoint, pool_size: 1, idle_after: 100)
    stream = unique_stream_name()
    {:ok, _ack} = S2.append(name, stream, [record("a")])
    Process.sleep(500)
    assert :sys.get_state(connection(name, stream)).appends == %{}

    capture_log(fn ->
      ProxyHelper.enable!(false)
      ProxyHelper.enable!(true)
      Process.sleep(500)
    end)

    assert Mint.HTTP.open?(:sys.get_state(connection(name, stream)).conn)
    assert {:ok, %S2.V1.StreamPosition{seq_num: 1}} = S2.check_tail(name, stream)
  end

  test "a connection that goes silent is dropped after heartbeat_deadline, and appends and listeners carry on over a new one",
       %{basin: basin, endpoint: endpoint} do
    name = start_client(basin, basin_endpoint: endpoint, pool_size: 1, heartbeat_deadline: 1_000)
    stream = unique_stream_name()
    {:ok, _ack} = S2.append(name, stream, [record("0")])
    {:ok, listener} = S2.listen(name, stream, from: 0)
    assert [%{body: "0"}] = listened(listener, 1)
    before = :sys.get_state(connection(name, stream)).conn

    log =
      capture_log(fn ->
        # Bytes go in, nothing comes back, and nothing closes.
        ProxyHelper.add_toxic!(:timeout, timeout: 0)

        # A caller whose timeout passes first gets :timeout; its record may
        # still be appended once the connection is back.
        assert {:error, :timeout} =
                 S2.append(name, unique_stream_name(), [record("late")], timeout: 200)

        writer =
          Task.async(fn ->
            Enum.map(1..20, fn number ->
              S2.append(name, stream, [record("#{number}")], timeout: 15_000)
            end)
          end)

        Process.sleep(2_500)
        ProxyHelper.remove_all_toxics!()
        assert Enum.all?(Task.await(writer, 20_000), &match?({:ok, _ack}, &1))
      end)

    assert log =~ "S2 connection lost, reconnecting: :silent"
    refute :sys.get_state(connection(name, stream)).conn.socket == before.socket
    assert_each_once_in_order(listened_all(listener, 20), 20)
  end

  test "while S2 is unreachable, unary calls fail at once, appends wait for the connection, and a call cut off by a drop fails",
       %{basin: basin, endpoint: endpoint} do
    stream = unique_stream_name()

    log =
      capture_log(fn ->
        ProxyHelper.enable!(false)
        name = start_client(basin, basin_endpoint: endpoint, pool_size: 1)

        # Locally the connect is refused; behind Docker's port mapping it's
        # accepted and closed. Either way the call fails at once.
        assert {:error, %S2.Error{reason: :unavailable}} = S2.check_tail(name, stream)
        writer = Task.async(fn -> S2.append(name, stream, [record("a")], timeout: 10_000) end)
        Process.sleep(500)
        ProxyHelper.enable!(true)
        assert {:ok, %{start: %{seq_num: 0}}} = Task.await(writer, 15_000)

        # A long-poll read is in flight when the connection drops.
        reader =
          Task.async(fn -> S2.read(name, stream, seq_num: 1, wait: 10, timeout: 15_000) end)

        Process.sleep(300)
        ProxyHelper.add_toxic!(:reset_peer, timeout: 0)
        assert {:error, %S2.Error{reason: :unavailable}} = Task.await(reader, 15_000)
        ProxyHelper.remove_all_toxics!()
        assert {:ok, %{start: %{seq_num: 1}}} = S2.append(name, stream, [record("b")])
      end)

    assert log =~ "S2 connection lost"
  end

  test "a listener from the tail that reconnects reads on from where it was, not from the new tail",
       %{basin: basin, endpoint: endpoint} do
    name = start_client(basin, basin_endpoint: endpoint, pool_size: 1)
    direct = start_client(basin, pool_size: 1)
    stream = unique_stream_name()
    {:ok, _ack} = S2.append(direct, stream, [record("before")])
    {:ok, listener} = S2.listen(name, stream, from: :tail)
    Process.sleep(500)

    capture_log(fn ->
      ProxyHelper.enable!(false)
      {:ok, _ack} = S2.append(direct, stream, [record("1"), record("2")])
      ProxyHelper.enable!(true)
      {:ok, _ack} = S2.append(direct, stream, [record("3")])
      assert bodies(listened(listener, 3)) == ["1", "2", "3"]
    end)
  end

  test "with latency, concurrent appends still batch and pipeline, and every caller gets its own range",
       %{basin: basin, endpoint: endpoint} do
    name = start_client(basin, basin_endpoint: endpoint, pool_size: 1)
    stream = unique_stream_name()
    {:ok, _ack} = S2.append(name, stream, [record("warm")])
    ProxyHelper.add_toxic!(:latency, latency: 100)

    {microseconds, acks} =
      :timer.tc(fn ->
        1..200
        |> Task.async_stream(fn number -> S2.append(name, stream, [record("#{number}")]) end,
          max_concurrency: 200
        )
        |> Enum.map(fn {:ok, {:ok, ack}} -> ack end)
      end)

    assert acks |> Enum.map(& &1.start.seq_num) |> Enum.sort() == Enum.to_list(1..200)
    # One at a time this would take 200 round trips.
    assert microseconds < 5_000_000
  end

  def forward(event, measurements, metadata, test),
    do: send(test, {:telemetry, event, measurements, metadata})

  test "a reset connection reports it was lost, and the reconnect", %{
    basin: basin,
    endpoint: endpoint
  } do
    id = "s2-lost-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      id,
      [[:s2, :connection, :lost], [:s2, :connection, :connect]],
      &__MODULE__.forward/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(id) end)

    name = start_client(basin, basin_endpoint: endpoint, pool_size: 1)
    stream = unique_stream_name()
    {:ok, _ack} = S2.append(name, stream, [record("0")])
    assert_received {:telemetry, [:s2, :connection, :connect], _measurements, %{error: nil}}

    capture_log(fn ->
      ProxyHelper.add_toxic!(:reset_peer, timeout: 0)
      writer = Task.async(fn -> S2.append(name, stream, [record("1")], timeout: 15_000) end)

      assert_receive {:telemetry, [:s2, :connection, :lost], %{},
                      %{basin: ^basin, endpoint: "localhost", error: _error}},
                     5_000

      ProxyHelper.remove_all_toxics!()
      assert {:ok, _ack} = Task.await(writer, 20_000)
    end)

    assert_received {:telemetry, [:s2, :connection, :connect], _measurements, %{error: nil}}
  end
end
