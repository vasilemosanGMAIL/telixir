defmodule Telixir.Test.Login.PathCheckTest do
  # Sets GIT_DIR in the OS environment, which every test in the VM shares.
  use ExUnit.Case, async: false

  alias Telixir.Test.Login.PathCheck

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    repo = Path.join(tmp_dir, "repo")
    git!(["init", "-q", repo])
    %{repo: repo}
  end

  test "a file git would commit is refused", %{repo: repo} do
    path = Path.join([repo, "sessions", "a.session"])
    assert {:error, message} = PathCheck.check(path)
    assert message =~ "inside a git work tree and not ignored"
  end

  test "an ignored file is fine", %{repo: repo} do
    ignore = Path.join(repo, ".gitignore")
    File.write!(ignore, "sessions/\n")
    path = Path.join([repo, "sessions", "a.session"])
    assert PathCheck.check(path) == :ok
  end

  test "with no git installed, there's nothing that would commit the file", %{repo: repo} do
    path = Path.join([repo, "sessions", "a.session"])
    old = System.get_env("PATH")
    on_exit(fn -> System.put_env("PATH", old) end)
    System.put_env("PATH", Path.join(repo, "no-bin"))

    assert PathCheck.check(path) == :ok
  end

  test "outside any repository is fine" do
    unique = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "telixir_test_path_check_#{unique}")
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, "a.session")
    assert PathCheck.check(path) == :ok
  end

  test "GIT_DIR in the environment doesn't redirect the check", %{
    tmp_dir: tmp_dir,
    repo: repo
  } do
    # A repository that ignores everything: pointed at it, git would say "ignored".
    other = Path.join(tmp_dir, "other")
    git!(["init", "-q", other])
    exclude = Path.join([other, ".git", "info", "exclude"])
    File.write!(exclude, "*\n")
    git_dir = Path.join(other, ".git")

    previous = System.get_env("GIT_DIR")
    System.put_env("GIT_DIR", git_dir)
    on_exit(fn -> restore("GIT_DIR", previous) end)

    path = Path.join([repo, "sessions", "a.session"])
    assert {:error, message} = PathCheck.check(path)
    assert message =~ "not ignored"
  end

  test "an error from git is refused, not taken for \"no repository\"", %{tmp_dir: tmp_dir} do
    # A `.git` file pointing nowhere: a broken repository, git can't tell what it ignores.
    dir = Path.join(tmp_dir, "broken")
    File.mkdir_p!(dir)
    dot_git = Path.join(dir, ".git")
    File.write!(dot_git, "gitdir: #{Path.join(tmp_dir, "missing")}\n")

    path = Path.join([dir, "sessions", "a.session"])
    assert {:error, message} = PathCheck.check(path)
    assert message =~ "git can't tell whether"
    assert message =~ "exit 128"
  end

  test "git exiting 128 with nothing to say is asked again, once; an explained error isn't" do
    {:ok, calls} = Agent.start_link(fn -> 0 end)

    silent_then_ok = fn ->
      case Agent.get_and_update(calls, &{&1, &1 + 1}) do
        0 -> {"", 128}
        _later -> {"", 0}
      end
    end

    assert PathCheck.retried(silent_then_ok, 2) == {"", 0}
    assert Agent.get(calls, & &1) == 2

    :ok = Agent.update(calls, fn _count -> 0 end)
    always_silent = fn -> Agent.get_and_update(calls, &{{"", 128}, &1 + 1}) end
    assert PathCheck.retried(always_silent, 2) == {"", 128}
    assert Agent.get(calls, & &1) == 2

    :ok = Agent.update(calls, fn _count -> 0 end)
    explained = fn -> Agent.get_and_update(calls, &{{"fatal: broken", 128}, &1 + 1}) end
    assert PathCheck.retried(explained, 2) == {"fatal: broken", 128}
    assert Agent.get(calls, & &1) == 1
  end

  defp git!(args) do
    {_output, 0} = System.cmd("git", args, stderr_to_stdout: true, env: [{"GIT_DIR", nil}])
    :ok
  end

  defp restore(name, nil), do: System.delete_env(name)
  defp restore(name, value), do: System.put_env(name, value)
end
