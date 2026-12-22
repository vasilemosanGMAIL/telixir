defmodule Telixir.Test.Fake.Connection do
  @moduledoc """
  The readers of a `Telixir.Test.Fake.Server`'s connections: one process accepts them, and each
  connection gets a process that reads its MTProto intermediate frames and hands every
  packet to the server, as a `{:packet, socket, packet}` call. They're linked to the server,
  so they stop with it.
  """

  @tag <<0xEE, 0xEE, 0xEE, 0xEE>>

  @doc "Accepts every connection to `listener`, for `server`."
  @spec accept_all(port(), pid()) :: :ok
  def accept_all(listener, server) do
    acceptor = spawn_link(fn -> accept(listener, server) end)
    :ok = :gen_tcp.controlling_process(listener, acceptor)
  end

  defp accept(listener, server) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        reader = spawn_link(fn -> start(socket, server) end)
        :ok = :gen_tcp.controlling_process(socket, reader)
        send(reader, :go)
        accept(listener, server)

      {:error, _closed} ->
        :ok
    end
  end

  defp start(socket, server) do
    receive do
      :go -> :ok
    end

    case :gen_tcp.recv(socket, 4, 5_000) do
      {:ok, @tag} -> read(socket, server)
      _other -> :gen_tcp.close(socket)
    end
  end

  defp read(socket, server) do
    with {:ok, <<size::little-32>>} <- :gen_tcp.recv(socket, 4),
         {:ok, packet} <- :gen_tcp.recv(socket, size) do
      :ok = GenServer.call(server, {:packet, socket, packet})
      read(socket, server)
    else
      _closed -> :ok
    end
  end
end
