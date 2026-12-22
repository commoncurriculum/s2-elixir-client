defmodule S2.ErrorTest do
  use ExUnit.Case, async: true

  describe "from_response/1" do
    test "parses JSON error body with code and message" do
      response = %{status: 400, body: %{"code" => "invalid_argument", "message" => "bad request"}}
      error = S2.Error.from_response(response)
      assert %S2.Error{} = error
      assert error.code == "invalid_argument"
      assert error.message == "bad request"
      assert error.status == 400
    end

    test "handles string body" do
      response = %{status: 500, body: "internal error"}
      error = S2.Error.from_response(response)
      assert error.code == nil
      assert error.message == "internal error"
      assert error.status == 500
    end

    test "handles nil body" do
      response = %{status: 404, body: nil}
      error = S2.Error.from_response(response)
      assert error.status == 404
      assert error.message == nil
    end
  end

  describe "retryable?/1" do
    test "a failed connection or an unreadable answer is, and a refusal only for a transient reason" do
      assert S2.Error.retryable?(S2.Error.unavailable("not connected to S2"))
      assert S2.Error.retryable?(S2.Error.from_terminal(<<1>>))
      assert S2.Error.retryable?(S2.Error.from_http(503, "draining"))
      assert S2.Error.retryable?(S2.Error.from_http(429, "slow down"))

      assert S2.Error.retryable?(
               S2.Error.from_http(409, ~s({"code":"transaction_conflict","message":"race"}))
             )

      refute S2.Error.retryable?(S2.Error.from_http(412, ~s({"fencing_token_mismatch":"a"})))

      refute S2.Error.retryable?(
               S2.Error.from_http(404, ~s({"code":"stream_not_found","message":"gone"}))
             )
    end
  end

  describe "reason" do
    test "an answer from S2 is refused" do
      assert %S2.Error{reason: :refused, status: 412, code: "fencing_token_mismatch"} =
               S2.Error.from_http(412, ~s({"fencing_token_mismatch":"a"}))

      assert %S2.Error{reason: :refused, status: 503} = S2.Error.from_http(503, "draining")
    end

    test "a frame this client can't read is an invalid response" do
      assert %S2.Error{reason: :invalid_response, status: nil} = S2.Error.from_terminal(<<1>>)
    end
  end

  describe "message/1" do
    test "nil status, nil code, message provided" do
      assert Exception.message(%S2.Error{reason: :unavailable, message: "oops"}) == "oops"
    end

    test "nil status, nil code, nil message" do
      assert Exception.message(%S2.Error{reason: :unavailable}) == "unknown error"
    end

    test "nil status, code provided, nil message" do
      assert Exception.message(%S2.Error{reason: :refused, code: "not_found"}) == "(not_found)"
    end

    test "nil status, code and message provided" do
      assert Exception.message(%S2.Error{reason: :refused, code: "not_found", message: "gone"}) ==
               "(not_found): gone"
    end

    test "status provided, nil code, nil message" do
      assert Exception.message(%S2.Error{reason: :refused, status: 500}) == "HTTP 500"
    end

    test "status provided, nil code, message provided" do
      assert Exception.message(%S2.Error{reason: :refused, status: 500, message: "bad"}) ==
               "HTTP 500: bad"
    end

    test "status and code provided, nil message" do
      assert Exception.message(%S2.Error{reason: :refused, status: 404, code: "not_found"}) ==
               "HTTP 404 (not_found)"
    end

    test "all fields provided" do
      assert Exception.message(%S2.Error{
               reason: :refused,
               status: 400,
               code: "invalid",
               message: "bad input"
             }) ==
               "HTTP 400 (invalid): bad input"
    end
  end
end
