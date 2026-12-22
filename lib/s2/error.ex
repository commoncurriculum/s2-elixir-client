defmodule S2.Error do
  @moduledoc """
  Error struct returned by all S2 operations (both control plane and data plane).

  Implements the `Exception` behaviour so it can be raised if needed, but is
  typically returned in `{:error, %S2.Error{}}` tuples.

  ## Fields

    * `:reason` — what went wrong:
      * `:refused` — S2 answered with an error status.
      * `:unavailable` — S2 couldn't be reached, or the connection or session
        failed before an answer.
      * `:invalid_response` — S2 answered with something this client can't read.
    * `:status` — HTTP status code (integer). Always present for HTTP errors and
      terminal S2S errors. May be `nil` for transport-level errors.
    * `:code` — Application error code string from S2 (e.g., `"not_found"`).
      Present when the server returns a structured JSON error body.
    * `:message` — Human-readable error description. Always present.
  """

  @type t :: %__MODULE__{
          reason: :refused | :unavailable | :invalid_response,
          status: integer() | nil,
          code: String.t() | nil,
          message: String.t() | nil
        }

  @enforce_keys [:reason]
  defexception [:reason, :code, :message, :status]

  @doc "The connection or session failed, or S2 couldn't be reached; `cause` says how."
  def unavailable(cause) when is_binary(cause),
    do: %__MODULE__{reason: :unavailable, message: cause}

  def unavailable(cause), do: %__MODULE__{reason: :unavailable, message: inspect(cause)}

  @doc "S2 answered with something this client can't read."
  def invalid_response(message), do: %__MODULE__{reason: :invalid_response, message: message}

  @impl true
  def message(%__MODULE__{status: nil, code: nil, message: msg}), do: msg || "unknown error"
  def message(%__MODULE__{status: nil, code: code, message: nil}), do: "(#{code})"
  def message(%__MODULE__{status: nil, code: code, message: msg}), do: "(#{code}): #{msg}"
  def message(%__MODULE__{status: status, code: nil, message: nil}), do: "HTTP #{status}"
  def message(%__MODULE__{status: status, code: nil, message: msg}), do: "HTTP #{status}: #{msg}"

  def message(%__MODULE__{status: status, code: code, message: nil}),
    do: "HTTP #{status} (#{code})"

  def message(%__MODULE__{status: status, code: code, message: msg}),
    do: "HTTP #{status} (#{code}): #{msg}"

  def from_response(%{status: status, body: %{"code" => code, "message" => message}}) do
    %__MODULE__{reason: :refused, code: code, message: message, status: status}
  end

  def from_response(%{status: status, body: body}) when is_binary(body) do
    %__MODULE__{reason: :refused, message: body, status: status}
  end

  def from_response(%{status: status, body: _body}) do
    %__MODULE__{reason: :refused, status: status}
  end

  @doc "An error from an HTTP status and its JSON (or plain) body."
  def from_http(status, body) do
    case Jason.decode(body) do
      {:ok, %{"code" => code, "message" => message}} ->
        %__MODULE__{reason: :refused, status: status, code: code, message: message}

      {:ok, %{"fencing_token_mismatch" => token}} ->
        %__MODULE__{
          reason: :refused,
          status: status,
          code: "fencing_token_mismatch",
          message: token
        }

      {:ok, %{"seq_num_mismatch" => tail}} ->
        %__MODULE__{
          reason: :refused,
          status: status,
          code: "seq_num_mismatch",
          message: "the tail is #{tail}"
        }

      _other ->
        %__MODULE__{reason: :refused, status: status, message: body}
    end
  end

  @doc "An error from a terminal S2S frame: a 2-byte status, then the JSON body."
  def from_terminal(<<status::16-big, body::binary>>), do: from_http(status, body)
  def from_terminal(body), do: invalid_response("malformed terminal frame: #{inspect(body)}")

  @doc """
  Whether trying again may succeed: anything but a refusal, or a refusal for
  a timeout, throttling, a server error (including `server_draining`), or a
  `transaction_conflict` (as when appends race to create a stream).
  """
  def retryable?(%__MODULE__{reason: :refused, status: status, code: code}),
    do: status in [408, 429] or status >= 500 or code == "transaction_conflict"

  def retryable?(%__MODULE__{}), do: true
end
