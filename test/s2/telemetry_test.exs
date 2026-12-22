defmodule S2.TelemetryTest do
  use S2.DataPlaneCase, async: false

  @moduletag :capture_log

  @events [
    [:s2, :append, :start],
    [:s2, :append, :stop],
    [:s2, :read, :start],
    [:s2, :read, :stop],
    [:s2, :check_tail, :start],
    [:s2, :check_tail, :stop],
    [:s2, :connection, :connect],
    [:s2, :connection, :lost],
    [:s2, :session, :end]
  ]

  setup do
    id = "s2-telemetry-#{System.unique_integer([:positive])}"
    :telemetry.attach_many(id, @events, &__MODULE__.forward/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  def forward(event, measurements, metadata, test),
    do: send(test, {:telemetry, event, measurements, metadata})

  test "append, read and check_tail each report a span with the stream, sizes and result", %{
    basin: basin
  } do
    name = start_client(basin, pool_size: 1)
    stream = unique_stream_name()

    assert_receive {:telemetry, [:s2, :connection, :connect], %{duration: duration},
                    %{basin: ^basin, endpoint: "localhost", error: nil}},
                   5_000

    assert duration > 0

    {:ok, ack} = S2.append(name, stream, [record("ab"), record("cde")])

    assert_received {:telemetry, [:s2, :append, :start], _measurements,
                     %{
                       name: ^name,
                       basin: ^basin,
                       stream: ^stream,
                       record_count: 2,
                       body_bytes: 5
                     }}

    assert_received {:telemetry, [:s2, :append, :stop], %{duration: _duration},
                     %{stream: ^stream, record_count: 2, body_bytes: 5, result: {:ok, ^ack}}}

    {:ok, batch} = S2.read(name, stream, seq_num: 0)

    assert_received {:telemetry, [:s2, :read, :stop], %{duration: _duration},
                     %{basin: ^basin, stream: ^stream, result: {:ok, ^batch}}}

    {:ok, tail} = S2.check_tail(name, stream)

    assert_received {:telemetry, [:s2, :check_tail, :stop], %{duration: _duration},
                     %{stream: ^stream, result: {:ok, ^tail}}}
  end

  test "a refused append reports its error as the span's result", %{basin: basin} do
    name = start_client(basin <> "-missing", pool_size: 1)
    stream = unique_stream_name()
    {:error, %S2.Error{} = error} = S2.append(name, stream, [record("a")])

    assert_received {:telemetry, [:s2, :append, :stop], _measurements,
                     %{stream: ^stream, result: {:error, ^error}}}
  end

  test "a failed connect reports its error" do
    start_client("no-basin", basin_endpoint: "http://localhost:1", pool_size: 1)

    assert_receive {:telemetry, [:s2, :connection, :connect], %{duration: _duration},
                    %{basin: "no-basin", endpoint: "localhost", error: %Mint.TransportError{}}},
                   5_000
  end

  test "a read refused for good ends its session with no retry", %{basin: basin} do
    name = start_client(basin <> "-missing", pool_size: 1)
    stream = unique_stream_name()
    {:ok, listener} = S2.listen(name, stream)
    assert_receive {S2, ^listener, {:error, %S2.Error{} = error}}, 5_000

    assert_received {:telemetry, [:s2, :session, :end], measurements,
                     %{stream: ^stream, kind: :read, error: ^error}}

    assert measurements == %{}
  end
end
