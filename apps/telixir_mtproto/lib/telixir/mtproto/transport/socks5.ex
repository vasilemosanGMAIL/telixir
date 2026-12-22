defmodule Telixir.MTProto.Transport.Socks5 do
  @moduledoc """
  A SOCKS5 client ([RFC 1928](https://www.rfc-editor.org/rfc/rfc1928)), with optional
  username and password ([RFC 1929](https://www.rfc-editor.org/rfc/rfc1929)): opens a TCP
  connection to a DC through a proxy. Once it's open, the proxy relays bytes both ways and
  the session speaks MTProto as on a direct connection.

  The DC is named by its IPv4 or IPv6 address, or by host name (resolved by the proxy). The
  password is sent as the RFC says, in the clear to the proxy: use one you reach over a
  network you trust.
  """

  @version 5
  @no_auth 0
  @password_auth 2
  @no_acceptable 0xFF
  # A proxy that hung up is {:socks5, :closed}, however the socket reports it: :closed, or a
  # reset or abort (Windows says :econnaborted), on the send or on the next recv, which one
  # depends on when the close arrives.
  @hung_up [:closed, :econnaborted, :econnreset, :epipe]

  @doc "Checks a username and password: 1 to 255 bytes each, as RFC 1929 allows."
  @spec validate_auth!(binary(), binary()) :: :ok
  def validate_auth!(user, pass)
      when byte_size(user) in 1..255 and byte_size(pass) in 1..255,
      do: :ok

  def validate_auth!(_user, _pass),
    do: raise(ArgumentError, "invalid :proxy: a SOCKS5 username and password are 1-255 bytes")

  @doc """
  Connects to `target` (`{host, port}`) through `proxy`, then applies `socket_options`'s
  `:active` mode. Errors: `{:socks5, reason}`, such as `:auth_failed`,
  `:connection_refused`, or `:closed` when the proxy hangs up during the handshake (however
  the socket reports it), or the socket's own.

  `timeout` covers the whole of it: the TCP connection and every reply, so a proxy that
  answers a byte at a time can't hold the caller longer.
  """
  @spec connect(
          Telixir.MTProto.Transport.proxy(),
          {:inet.socket_address() | :inet.hostname(), :inet.port_number()},
          [:gen_tcp.connect_option()],
          timeout()
        ) :: {:ok, :gen_tcp.socket()} | {:error, term()}
  def connect({:socks5, host, port, opts}, target, socket_options, timeout) do
    active = :proplists.get_value(:active, socket_options, true)
    passive = [{:active, false} | List.keydelete(socket_options, :active, 0)]

    deadline = System.monotonic_time(:millisecond) + timeout

    with {:ok, socket} <- :gen_tcp.connect(host, port, passive, timeout) do
      case negotiate(socket, opts, target, deadline) do
        :ok ->
          :ok = :inet.setopts(socket, active: active)
          {:ok, socket}

        {:error, reason} ->
          :gen_tcp.close(socket)
          {:error, reason}
      end
    end
  end

  defp negotiate(socket, opts, target, deadline) do
    with :ok <- greet(socket, opts, deadline),
         :ok <- write(socket, request(target)) do
      reply(socket, deadline)
    end
  end

  defp greet(socket, opts, deadline) do
    credentials = {Keyword.get(opts, :username), Keyword.get(opts, :password)}
    methods = if credentials == {nil, nil}, do: [@no_auth], else: [@no_auth, @password_auth]

    with :ok <- write(socket, [@version, length(methods) | methods]),
         {:ok, <<@version, method>>} <- recv(socket, 2, deadline) do
      authenticate(socket, method, credentials, deadline)
    else
      # Not SOCKS5 (a SOCKS4 server, or garbage): an error, never a crash.
      {:ok, _other} -> {:error, {:socks5, :bad_reply}}
      error -> error
    end
  end

  defp authenticate(_socket, @no_auth, _credentials, _timeout), do: :ok

  defp authenticate(socket, @password_auth, {user, pass}, deadline) when is_binary(user) do
    login = [1, byte_size(user), user, byte_size(pass), pass]

    with :ok <- write(socket, login) do
      case recv(socket, 2, deadline) do
        {:ok, <<1, 0>>} -> :ok
        {:ok, <<_version, _status>>} -> {:error, {:socks5, :auth_failed}}
        error -> error
      end
    end
  end

  defp authenticate(_socket, @no_acceptable, _credentials, _timeout),
    do: {:error, {:socks5, :no_acceptable_auth}}

  defp authenticate(_socket, _method, _credentials, _timeout),
    do: {:error, {:socks5, :bad_reply}}

  # CONNECT, by address type: 1 IPv4, 4 IPv6, 3 a host name.
  defp request({{a, b, c, d}, port}), do: [@version, 1, 0, 1, a, b, c, d, <<port::16>>]

  defp request({{_a, _b, _c, _d, _e, _f, _g, _h} = ip, port}),
    do: [@version, 1, 0, 4, for(part <- Tuple.to_list(ip), do: <<part::16>>), <<port::16>>]

  defp request({host, port}) do
    name = to_string(host)
    [@version, 1, 0, 3, byte_size(name), name, <<port::16>>]
  end

  defp reply(socket, deadline) do
    case recv(socket, 4, deadline) do
      {:ok, <<@version, 0, 0, type>>} -> skip_bound_address(socket, type, deadline)
      {:ok, <<@version, code, _reserved, _type>>} -> {:error, {:socks5, failure(code)}}
      {:ok, _other} -> {:error, {:socks5, :bad_reply}}
      error -> error
    end
  end

  # The address the proxy bound for us, then its port: of no use here, but on the wire.
  defp skip_bound_address(socket, 1, deadline), do: skip(socket, 4 + 2, deadline)
  defp skip_bound_address(socket, 4, deadline), do: skip(socket, 16 + 2, deadline)

  defp skip_bound_address(socket, 3, deadline) do
    with {:ok, <<length>>} <- recv(socket, 1, deadline), do: skip(socket, length + 2, deadline)
  end

  defp skip_bound_address(_socket, _type, _deadline), do: {:error, {:socks5, :bad_reply}}

  defp skip(socket, count, deadline) do
    with {:ok, _bytes} <- recv(socket, count, deadline), do: :ok
  end

  defp failure(1), do: :general_failure
  defp failure(2), do: :not_allowed
  defp failure(3), do: :network_unreachable
  defp failure(4), do: :host_unreachable
  defp failure(5), do: :connection_refused
  defp failure(6), do: :ttl_expired
  defp failure(7), do: :command_not_supported
  defp failure(8), do: :address_type_not_supported
  defp failure(_code), do: :bad_reply

  defp write(socket, bytes) do
    case :gen_tcp.send(socket, bytes) do
      :ok -> :ok
      {:error, reason} -> socket_error(reason)
    end
  end

  defp recv(socket, count, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    case :gen_tcp.recv(socket, count, left) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> socket_error(reason)
    end
  end

  defp socket_error(reason) when reason in @hung_up, do: {:error, {:socks5, :closed}}
  defp socket_error(reason), do: {:error, reason}
end
