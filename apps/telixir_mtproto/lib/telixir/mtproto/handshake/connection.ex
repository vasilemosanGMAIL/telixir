defmodule Telixir.MTProto.Handshake.Connection do
  @moduledoc """
  Runs `Telixir.MTProto.Handshake` over its own TCP connection (intermediate transport), then closes
  it. The calling process blocks until the key exists or the exchange fails.

      {:ok, %{auth_key: key, server_salt: salt, time_offset: offset}} =
        Telixir.MTProto.Handshake.Connection.create({149, 154, 167, 40}, 443, dc: 2, test: true)
  """

  alias Telixir.MTProto.Error
  alias Telixir.MTProto.Handshake
  alias Telixir.MTProto.MsgId
  alias Telixir.MTProto.PlainMessage
  alias Telixir.MTProto.Transport.Intermediate

  @default_timeout 10_000
  # The key exchange's answers are under 1 KB: a larger size is refused before any read, so
  # a server can't make the client wait for (or allocate) gigabytes.
  @max_answer 64 * 1024
  @socket_options [:binary, packet: :raw, active: false, nodelay: true]

  @typedoc "`Telixir.MTProto.Handshake` options, plus `:timeout` in ms per step (default 10 s)."
  @type option :: Handshake.option() | {:timeout, timeout()}

  @doc "Connects to `host:port` and creates an auth key."
  @spec create(:inet.socket_address() | :inet.hostname(), :inet.port_number(), [option()]) ::
          {:ok, Handshake.result()} | {:error, Error.t()}
  def create(host, port, opts) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    case :gen_tcp.connect(host, port, @socket_options, timeout) do
      {:ok, socket} -> run(socket, opts, timeout)
      {:error, reason} -> {:error, Error.new({:socket, reason})}
    end
  end

  defp run(socket, opts, timeout) do
    {state, body} = Handshake.start(opts)

    with :ok <- send_bytes(socket, Intermediate.tag()) do
      exchange(socket, state, body, 0, timeout)
    end
  after
    :gen_tcp.close(socket)
  end

  defp exchange(socket, state, body, last_msg_id, timeout) do
    msg_id = MsgId.next(last_msg_id, 0)

    packet =
      msg_id
      |> PlainMessage.wrap(body)
      |> Intermediate.frame()

    with :ok <- send_bytes(socket, packet),
         {:ok, answer} <- receive_body(socket, timeout) do
      case Handshake.handle(state, answer) do
        {:send, next, next_body} -> exchange(socket, next, next_body, msg_id, timeout)
        done -> done
      end
    end
  end

  defp receive_body(socket, timeout) do
    with {:ok, <<size::little-32>>} <- receive_bytes(socket, 4, timeout),
         :ok <- check_size(size),
         {:ok, packet} <- receive_bytes(socket, size, timeout) do
      unwrap(packet)
    end
  end

  defp check_size(size) when size <= @max_answer, do: :ok
  defp check_size(_size), do: {:error, Error.new({:decode, :packet_too_large})}

  defp unwrap(<<code::little-signed-32>>) when code < 0,
    do: {:error, Error.new({:transport, code})}

  defp unwrap(packet) do
    case PlainMessage.unwrap(packet) do
      {:ok, _msg_id, body} -> {:ok, body}
      :error -> {:error, Error.new({:decode, :not_plain_message})}
    end
  end

  defp send_bytes(socket, iodata) do
    case :gen_tcp.send(socket, iodata) do
      :ok -> :ok
      {:error, reason} -> {:error, Error.new({:socket, reason})}
    end
  end

  defp receive_bytes(socket, size, timeout) do
    case :gen_tcp.recv(socket, size, timeout) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> {:error, Error.new({:socket, reason})}
    end
  end
end
