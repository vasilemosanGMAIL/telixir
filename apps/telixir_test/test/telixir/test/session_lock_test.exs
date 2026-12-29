defmodule Telixir.Test.SessionLockTest do
  use ExUnit.Case, async: true

  alias Telixir.Test.SessionLock
  alias Telixir.Test.SessionLock.LockFile

  @moduletag :tmp_dir

  # Each server plays the lock of one run (one BEAM instance).
  setup %{tmp_dir: dir} do
    path = Path.join(dir, "agent.session")
    %{path: path, one: start_run(:one), two: start_run(:two)}
  end

  test "a second run is refused, with who has it and what to do", context do
    %{path: path, one: one, two: two} = context
    assert {:ok, :acquired} = SessionLock.acquire(path, one)
    assert {:error, message} = SessionLock.acquire(path, two)
    assert message =~ "another run is using the session #{path} (process #{System.pid()})"
    [file] = lock_files(path)
    assert message =~ "delete #{file}"

    # The refused run leaves nothing, and the first still has it.
    assert {:error, _busy} = SessionLock.acquire(path, two)
    assert lock_files(path) == [file]
  end

  test "the run that has it can ask again, and gives it back", context do
    %{path: path, one: one, two: two} = context
    assert {:ok, :acquired} = SessionLock.acquire(path, one)
    assert {:ok, :held} = SessionLock.acquire(path, one)
    assert :ok = SessionLock.release(path, two)
    assert {:error, _busy} = SessionLock.acquire(path, two)

    assert :ok = SessionLock.release(path, one)
    assert lock_files(path) == []
    assert {:ok, :acquired} = SessionLock.acquire(path, two)
    assert {:error, _busy} = SessionLock.acquire(path, one)
  end

  test "other sessions, and files that only look alike, don't matter", context do
    %{path: path, one: one, two: two} = context
    assert {:ok, :acquired} = SessionLock.acquire(path, one)
    assert {:ok, :acquired} = SessionLock.acquire(path <> "2", two)
    assert :ok = SessionLock.release(path, one)

    token = String.duplicate("a", 32)

    alike = [
      path,
      path <> ".lock-notes",
      path <> ".lock-0a1b2c3d-1-99999-" <> token,
      path <> ".lock-0a1b2c3d-1-80-" <> token <> ".bak"
    ]

    for file <- alike, do: File.write!(file, "kept")
    assert {:ok, :acquired} = SessionLock.acquire(path, one)
    for file <- alike, do: assert(File.read!(file) == "kept")
  end

  test "a run that stopped gives it back; one that was killed leaves a file, not a lock",
       context do
    %{path: path, one: one, two: two} = context
    assert {:ok, :acquired} = SessionLock.acquire(path, one)
    :ok = stop_supervised(:one)
    assert lock_files(path) == []

    assert {:ok, :acquired} = SessionLock.acquire(path, two)
    [left] = lock_files(path)
    ref = Process.monitor(two)
    Process.exit(two, :kill)
    assert_receive {:DOWN, ^ref, :process, ^two, :killed}
    assert lock_files(path) == [left]

    three = start_run(:three)
    assert {:ok, :acquired} = SessionLock.acquire(path, three)
    refute left in lock_files(path)
  end

  test "a dead run's port taken by another program isn't the run", %{path: path, one: one} do
    port = other_program("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n")
    left = LockFile.name(path, port, String.duplicate("a", 32))
    File.write!(left, "")
    assert {:ok, :acquired} = SessionLock.acquire(path, one)
    refute File.exists?(left)
  end

  test "a run that doesn't answer in time still has it", %{path: path} do
    # Stopped, say: it takes the connection and says nothing.
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    silent = LockFile.name(path, port, String.duplicate("a", 32))
    File.write!(silent, "")
    hurried = start_run(:hurried, answer_timeout: 50)

    assert {:error, message} = SessionLock.acquire(path, hurried)
    assert message =~ "delete #{silent}"
    assert lock_files(path) == [silent]
  end

  test "a run on another host can't be asked: its lock stays", context do
    %{path: path, one: one} = context
    # Nobody listens there on this host, which says nothing about the other's.
    {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    foreign = "#{path}.lock-00000000-7-#{port}-#{String.duplicate("a", 32)}"
    File.write!(foreign, "")

    assert {:error, message} = SessionLock.acquire(path, one)
    assert message =~ "(process 7 of another computer or container)"
    assert message =~ "delete #{foreign}"
    assert lock_files(path) == [foreign]
  end

  test "it answers every run that asks", context do
    %{path: path, one: one} = context
    assert {:ok, :acquired} = SessionLock.acquire(path, one)
    [port, token] = Regex.run(~r/-(\d+)-(\w+)$/, hd(lock_files(path)), capture: :all_but_first)

    for _run <- 1..3 do
      {:ok, socket} =
        :gen_tcp.connect({127, 0, 0, 1}, String.to_integer(port), [:binary, active: false])

      :ok = :gen_tcp.send(socket, "x")
      assert {:ok, ^token} = :gen_tcp.recv(socket, 32, 5_000)
      :ok = :gen_tcp.close(socket)
    end
  end

  test "one given back a moment later is taken", context do
    %{path: path, one: one, two: two} = context
    assert {:ok, :acquired} = SessionLock.acquire(path, one)
    {:ok, _timer} = :timer.apply_after(50, SessionLock, :release, [path, one])
    assert {:ok, :acquired} = SessionLock.acquire(path, two)
  end

  test "of runs that start together, one at most gets it", %{path: path} do
    runs = for number <- 1..6, do: start_run({:together, number})

    results =
      runs
      |> Task.async_stream(&SessionLock.acquire(path, &1), max_concurrency: 6, timeout: 30_000)
      |> Enum.map(fn {:ok, result} -> elem(result, 0) end)

    assert Enum.count(results, &(&1 == :ok)) <= 1
    assert length(lock_files(path)) == Enum.count(results, &(&1 == :ok))
  end

  test "a folder that can't be written is an error, not a crash", %{path: path, one: one} do
    File.write!(path, "a file, not a folder")
    inside = Path.join(path, "agent.session")
    assert {:error, message} = SessionLock.acquire(inside, one)
    assert message =~ "can't lock the session file #{inside}"
    assert Process.alive?(one)
  end

  # Windows has no such permission.
  @tag skip: match?({:win32, _name}, :os.type())
  test "a folder that can't be listed is an error, and the run keeps its other locks", context do
    %{path: path, tmp_dir: dir, one: one, two: two} = context
    assert {:ok, :acquired} = SessionLock.acquire(path, one)

    hidden = Path.join(dir, "hidden")
    File.mkdir_p!(hidden)
    File.chmod!(hidden, 0o300)
    on_exit(fn -> File.chmod!(hidden, 0o700) end)
    inside = Path.join(hidden, "agent.session")

    case File.ls(hidden) do
      # Root lists any folder.
      {:ok, _names} ->
        :ok

      {:error, :eacces} ->
        assert {:error, message} = SessionLock.acquire(inside, one)
        assert message =~ "can't lock the session file #{inside}"
        File.chmod!(hidden, 0o700)
        assert File.ls!(hidden) == []
    end

    assert {:error, _busy} = SessionLock.acquire(path, two)
  end

  defp start_run(id, opts \\ []) do
    start = {SessionLock, :start_link, [opts]}
    start_supervised!(%{id: id, restart: :temporary, start: start})
  end

  defp lock_files(path) do
    folder = Path.dirname(path)
    names = File.ls!(folder)
    start = Path.basename(path) <> ".lock-"
    for name <- names, String.starts_with?(name, start), do: Path.join(folder, name)
  end

  defp other_program(answer) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :gen_tcp.accept(listener)
         {:ok, _question} = :gen_tcp.recv(socket, 0)
         :ok = :gen_tcp.send(socket, answer)
         :gen_tcp.recv(socket, 0)
       end}
    )

    port
  end
end
