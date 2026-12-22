defmodule Telixir.Test.Login.PathCheck do
  @moduledoc """
  Keeps session files out of git: a path inside a work tree that git doesn't ignore is
  refused. Where there's no git, or no repository, there's nothing to check.

  Only git's own answers count: "ignored" (exit 0) and "not a git repository" are fine,
  "not ignored" (exit 1) is refused, and so is any other error (a repository git refuses
  to read, such as one with dubious ownership, or a broken one): the check can't tell
  whether the file would be committed. Variables that point git at another repository
  (`GIT_DIR`, `GIT_WORK_TREE`, ...) are removed, so git looks where the file is.
  """

  # A session file git would commit is a secret one push away from the world. git gets
  # none of the secrets in this environment, nothing that moves its repository, and the
  # C locale, so its messages can be matched.
  @env for(
         name <- ~w(TG_API_ID TG_API_HASH TG_SESSION_KEY GIT_DIR GIT_WORK_TREE
                       GIT_COMMON_DIR GIT_INDEX_FILE GIT_CEILING_DIRECTORIES
                       GIT_DISCOVERY_ACROSS_FILESYSTEM),
         do: {name, nil}
       ) ++ [{"LC_ALL", "C"}, {"LANGUAGE", nil}]

  # Discovery that walks up to the root without finding a repository. A `.git` file that
  # points nowhere ("not a git repository: <path>") is a broken repository, not this.
  @no_repo "not a git repository (or any"

  @doc "`:ok`, or an error when git would commit a file at `path` (or can't tell)."
  @spec check(Path.t()) :: :ok | {:error, String.t()}
  # The path is the project's own config (Telixir.Test.Account), not anyone's input: its folder is
  # made here, where the session will be written.
  # sobelow_skip ["CI.System", "Traversal.FileModule"]
  def check(path) do
    dir = Path.dirname(path)
    :ok = File.mkdir_p(dir)

    case System.find_executable("git") do
      # No git installed: nothing on this machine commits the file with git.
      nil ->
        :ok

      git ->
        args = ["-C", dir, "check-ignore", "-q", path]

        {output, status} =
          retried(fn -> System.cmd(git, args, stderr_to_stdout: true, env: @env) end, 2)

        verdict(path, status, output)
    end
  end

  @doc false
  # git for Windows now and then exits 128 with nothing to say (seen in the test suite, cause
  # unknown): asked again, it answers. Any error git explains is final.
  @spec retried((-> {String.t(), non_neg_integer()}), pos_integer()) ::
          {String.t(), non_neg_integer()}
  def retried(git, tries) do
    case git.() do
      {"", 128} when tries > 1 -> retried(git, tries - 1)
      answer -> answer
    end
  end

  defp verdict(_path, 0, _output), do: :ok

  defp verdict(path, 1, _output),
    do:
      {:error,
       "#{path} is inside a git work tree and not ignored: keep sessions out of the project (see Telixir.Test.Account)"}

  defp verdict(path, status, output) do
    if String.contains?(output, @no_repo) do
      :ok
    else
      reason = String.trim(output)

      {:error,
       "git can't tell whether #{path} would be committed (exit #{status}: #{reason}): " <>
         "fix the repository or keep sessions out of it (see Telixir.Test.Account)"}
    end
  end
end
