defmodule Telixir.Client.Download.Sink do
  @moduledoc """
  Where a download's parts go (`Telixir.Client.Download`):

    * a path - written as the parts come to `PATH.<random>.part`, opened exclusively (never an
      existing file, never through a symlink planted there), renamed to `PATH` once complete.
      Whatever happens otherwise (an error, a full disk, a progress callback that raises, an
      exit), the file is closed and the temporary removed. Only a caller killed outright
      (`Process.exit(pid, :kill)`, the VM stopping) skips that cleanup and leaves the `.part`
      file behind. The temporary is made readable by its owner only (mode `0600`) right after
      it's created, before any byte goes in, so the finished file keeps that mode. Between the
      two, the file has the umask's mode for a moment: someone who opens it then can read what
      follows. So download into a folder only its owner can read (Erlang can't create a file
      with a mode). Windows has no such mode, and some Linux volumes (vfat, CIFS) can't set
      it: there the folder's access rules apply
    * `:binary` - appended to one binary as the parts come, up to `:max_size` bytes: a bigger
      file is refused before any request when its size is known, and stops the download when
      it isn't. Each part is copied in and dropped, so the peak is about 1.7 times the file
      (35 MiB for 20 MiB, measured), against twice the file when the parts were kept and
      joined at the end: the rest is the room the BEAM reserves as a binary grows. Big files
      belong in a path or a stream
    * `:stream` - the lazy stream itself (`Telixir.Client.Download.Parts`)
  """

  alias Telixir.Client.Download.Parts

  @doc "Delivers the parts of `job` to `to`: a path, `:binary` or `:stream`."
  @spec deliver(Parts.job(), Path.t() | :binary | :stream) ::
          {:ok, Path.t() | binary() | Enumerable.t()} | {:error, Telixir.Error.t()}
  def deliver(job, :stream), do: {:ok, Parts.stream(job)}
  def deliver(job, :binary), do: collect(job)
  def deliver(job, path) when is_binary(path), do: write(job, path)

  defp collect(%{source: %{size: size}, max_size: max}) when is_integer(size) and size > max,
    do: {:error, too_big(max)}

  defp collect(job) do
    parts = Parts.stream(job)

    case Enum.reduce_while(parts, <<>>, &gather(&1, &2, job.max_size)) do
      {:error, error} -> {:error, error}
      joined -> {:ok, joined}
    end
  rescue
    error in Telixir.Error -> {:error, error}
  end

  # Halting the stream stops the parts being fetched.
  defp gather(bytes, joined, max) do
    if byte_size(joined) + byte_size(bytes) > max,
      do: {:halt, {:error, too_big(max)}},
      else: {:cont, <<joined::binary, bytes::binary>>}
  end

  defp too_big(max) do
    message = "the file is over #{max} bytes (:max_size): download it to a path or a stream"
    Telixir.Error.new(:file_too_big, message)
  end

  # The path is the developer's own argument to Telixir.download/2: writing the file there is the
  # point. A path built from what a user typed must be checked by the app first, as for any
  # File call.
  # sobelow_skip ["Traversal.FileModule"]
  defp write(job, path) do
    temporary = "#{path}.#{Base.url_encode64(:crypto.strong_rand_bytes(6))}.part"

    with {:ok, device} <- open(temporary, path) do
      try do
        result = write_parts(job, device)
        closed = File.close(device)
        finish(result, closed, temporary, path)
      after
        # Already done on success (the file was closed, the temporary renamed): then these
        # are no-ops.
        _closed = File.close(device)
        _removed = File.rm(temporary)
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp open(temporary, path) do
    case File.open(temporary, [:write, :binary, :exclusive]) do
      {:ok, device} -> restrict(device, temporary, path)
      {:error, reason} -> {:error, cant_write(path, reason)}
    end
  end

  # Owner-only, once per file before any part is written. Windows has no Unix modes (chmod
  # only toggles read-only there): a failure there is not an error.
  # sobelow_skip ["Traversal.FileModule"]
  defp restrict(device, temporary, path) do
    changed = File.chmod(temporary, 0o600)

    case {changed, :os.type()} do
      {:ok, _os} ->
        {:ok, device}

      {{:error, _reason}, {:win32, _name}} ->
        {:ok, device}

      # A volume without Unix modes refuses chmod even on our own new file.
      {{:error, reason}, _os} when reason in [:eperm, :enotsup] ->
        {:ok, device}

      {{:error, reason}, _os} ->
        _closed = File.close(device)
        _removed = File.rm(temporary)
        {:error, cant_write(path, reason)}
    end
  end

  defp write_parts(job, device) do
    parts = Parts.stream(job)
    Enum.each(parts, &IO.binwrite(device, &1))
  rescue
    error in Telixir.Error -> {:error, error}
    # IO.binwrite/2 raises for a full disk or a failing device.
    error in ErlangError -> {:error, cant_write("the file", Exception.message(error))}
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp finish(:ok, :ok, temporary, path) do
    case File.rename(temporary, path) do
      :ok -> {:ok, path}
      {:error, reason} -> {:error, cant_write(path, reason)}
    end
  end

  defp finish(:ok, {:error, reason}, _temporary, path), do: {:error, cant_write(path, reason)}
  defp finish({:error, error}, _closed, _temporary, _path), do: {:error, error}

  defp cant_write(path, reason),
    do: Telixir.Error.new(:file_invalid, "can't write #{path} (#{reason})")
end
