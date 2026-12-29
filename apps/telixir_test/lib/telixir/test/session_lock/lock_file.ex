defmodule Telixir.Test.SessionLock.LockFile do
  @moduledoc false

  # The files of Telixir.Test.SessionLock: empty, with all they say in their name,
  # `NAME.session.lock-HOST-PID-PORT-TOKEN`, so there's no moment when one is only half written. The
  # folder is the session's, from the project's own config (Telixir.Test.Account). HOST is a hash
  # of the computer's name: a container, or another computer, that shares the folder has a
  # loopback of its own, so a port there says nothing about a run here.

  @infix ".lock-"

  @typedoc "A run's lock file: whether it's on this host, its OS process, port and token."
  @type t :: %{
          file: Path.t(),
          here?: boolean(),
          pid: String.t(),
          port: 1..65_535,
          token: String.t()
        }

  @doc "The lock file of this run, listening on `port` with `token`, for the session at `path`."
  @spec name(Path.t(), :inet.port_number(), String.t()) :: Path.t()
  def name(path, port, token),
    do: "#{path}#{@infix}#{host()}-#{System.pid()}-#{port}-#{token}"

  defp host do
    {:ok, name} = :inet.gethostname()
    <<short::binary-size(4), _rest::binary>> = :crypto.hash(:sha256, name)
    Base.encode16(short, case: :lower)
  end

  @doc "Creates `file`, and its folder if it isn't there."
  @spec create(Path.t()) :: :ok | {:error, File.posix()}
  # sobelow_skip ["Traversal.FileModule"]
  def create(file) do
    folder = Path.dirname(file)
    with :ok <- File.mkdir_p(folder), do: File.write(file, "", [:exclusive])
  end

  @doc "Deletes `file`, if it's still there."
  @spec delete(Path.t()) :: :ok
  # sobelow_skip ["Traversal.FileModule"]
  def delete(file) do
    _gone = File.rm(file)
    :ok
  end

  @doc "The lock files of the session at `path` but `own`: other runs', alive or not."
  @spec others(Path.t(), Path.t()) :: {:ok, [t()]} | {:error, File.posix()}
  def others(path, own) do
    folder = Path.dirname(path)
    start = Path.basename(path) <> @infix

    with {:ok, names} <- File.ls(folder) do
      others = List.delete(names, Path.basename(own))
      {:ok, Enum.flat_map(others, &parse(folder, &1, start))}
    end
  end

  # Whatever else is in the folder isn't one.
  defp parse(folder, name, start) do
    with true <- String.starts_with?(name, start),
         rest = String.replace_prefix(name, start, ""),
         [host, pid, digits, token] <-
           Regex.run(~r/\A([0-9a-f]{8})-(\d+)-(\d{1,5})-([0-9a-f]{32})\z/, rest,
             capture: :all_but_first
           ),
         port when port in 1..65_535 <- String.to_integer(digits) do
      file = Path.join(folder, name)
      [%{file: file, here?: host == host(), pid: pid, port: port, token: token}]
    else
      _not_one -> []
    end
  end
end
