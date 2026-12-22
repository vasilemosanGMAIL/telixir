# Build local Hex packages without publishing anything to hex.pm.
# mix run --no-start tools/local_hex.exs [--directory DIR] [--version VERSION]
defmodule TelixirLocalHex do
  @moduledoc false
  @apps [:telixir_tl, :telixir_mtproto, :telixir, :telixir_test]
  @repo "telixir_local"
  @root Path.expand("..", __DIR__)

  @doc false
  @spec main([String.t()]) :: :ok
  def main(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args, strict: [directory: :string, version: :string])

    if rest != [] or invalid != [], do: Mix.raise("Expected --directory DIR or --version VERSION")

    directory =
      opts |> Keyword.get(:directory, "~/.local/share/telixir_local_hex") |> Path.expand()

    if directory == @root or String.starts_with?(directory, @root <> "/"),
      do: Mix.raise("Keep the registry and signing key outside the source checkout")

    version = Keyword.get(opts, :version, "0.3.0-local.1")

    unless match?({:ok, _version}, Version.parse(version)),
      do: Mix.raise("Invalid package version")

    packages = Enum.map(@apps, &metadata/1)
    Enum.each(packages, &validate!/1)
    public = Path.join(directory, "public")
    tarballs = Path.join(public, "tarballs")
    File.mkdir_p!(tarballs)
    # unique_integer/1 is VM-local; independent CLI processes share the OS temp directory.
    temporary_suffix =
      12
      |> :crypto.strong_rand_bytes()
      |> Base.url_encode64(padding: false)

    temporary = Path.join(System.tmp_dir!(), "telixir-hex-" <> temporary_suffix)
    File.mkdir!(temporary)

    try do
      for package <- packages, do: build(package, temporary, tarballs, version)
      key = signing_key(directory)

      command!(
        "mix",
        ["hex.registry", "build", public, "--name", @repo, "--private-key", key],
        @root
      )

      IO.puts("Local Hex repository: #{@repo}; version: #{version}")
      IO.puts("Serve only this directory on localhost: #{public}")
      IO.puts("Register its public key with mix hex.repo add: #{Path.join(public, "public_key")}")
      :ok
    after
      File.rm_rf!(temporary)
    end
  end

  defp metadata(app) do
    path = Path.join([@root, "apps", Atom.to_string(app)])

    # Package metadata describes production use, even when invoked from dev/test.
    # Restore the caller's environment on success and on failed project loading.
    original_env = Mix.env()

    try do
      Mix.env(:prod)

      Mix.Project.in_project(app, path, fn module ->
        project = Mix.Project.config()
        %{app: app, path: path, project: project, application: module.application()}
      end)
    after
      Mix.env(original_env)
    end
  end

  defp validate!(package) do
    metadata = Keyword.fetch!(package.project, :package)

    unless is_list(metadata[:licenses]) and metadata[:licenses] != [] and
             is_map(metadata[:links]) and map_size(metadata[:links]) > 0 do
      Mix.raise("#{package.app}: declare package licenses and links before building Hex packages")
    end
  end

  defp build(package, temporary, tarballs, version) do
    stage = Path.join(temporary, Atom.to_string(package.app))
    File.mkdir!(stage)
    metadata = Keyword.fetch!(package.project, :package)
    files = Enum.reject(metadata[:files], &(&1 in ["mix.exs", "LICENSE"]))
    for file <- files, do: File.cp_r!(Path.join(package.path, file), Path.join(stage, file))
    File.cp!(Path.join(@root, "LICENSE"), Path.join(stage, "LICENSE"))
    File.write!(Path.join(stage, "mix.exs"), project_source(package, version, files))
    tarball = "#{package.app}-#{version}.tar"
    output = Path.join(temporary, tarball)
    command!("mix", ["hex.build", "--output", output], stage)
    destination = Path.join(tarballs, tarball)

    if File.exists?(destination) and File.read!(destination) != File.read!(output) do
      Mix.raise("#{tarball} already exists with different content; use a new version")
    end

    File.cp!(output, destination)
  end

  defp project_source(package, version, files) do
    module = "#{Macro.camelize(Atom.to_string(package.app))}.LocalHex.MixProject"
    metadata = Keyword.fetch!(package.project, :package)

    package_opts =
      Keyword.take(metadata, [:licenses, :links]) ++ [files: files ++ ["mix.exs", "LICENSE"]]

    config = [
      app: package.app,
      version: version,
      elixir: package.project[:elixir],
      description: package.project[:description],
      package: package_opts,
      deps: dependencies(package.project[:deps], version)
    ]

    source = """
    defmodule #{module} do
      use Mix.Project
      def project, do: #{inspect(config, limit: :infinity, printable_limit: :infinity)}
      def application, do: #{inspect(package.application, limit: :infinity)}
    end
    """

    source |> Code.format_string!() |> IO.iodata_to_binary()
  end

  defp dependencies(deps, version) do
    Enum.flat_map(deps, fn
      {app, opts} when is_list(opts) ->
        cond do
          opts[:in_umbrella] -> [{app, version, repo: @repo}]
          production?(opts) -> Mix.raise("#{app}: a package version is required")
          true -> []
        end

      {app, requirement, opts} ->
        if production?(opts) do
          if Enum.any?([:git, :github, :path], &Keyword.has_key?(opts, &1)),
            do: Mix.raise("#{app}: production package dependencies must use Hex")

          [{app, requirement, Keyword.put(opts, :repo, "hexpm")}]
        else
          []
        end

      {app, requirement} ->
        [{app, requirement, repo: "hexpm"}]
    end)
  end

  defp production?(opts) do
    opts |> Keyword.get(:only, :prod) |> List.wrap() |> Enum.member?(:prod)
  end

  defp signing_key(directory) do
    key = Path.join(directory, "private_key.pem")

    unless File.exists?(key) do
      File.write!(key, "", [:exclusive])
      File.chmod!(key, 0o600)

      command!(
        "openssl",
        ["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:3072", "-out", key],
        @root
      )
    end

    File.chmod!(key, 0o600)
    key
  end

  defp command!(executable, args, directory) do
    case System.cmd(executable, args, cd: directory, stderr_to_stdout: true) do
      {output, 0} -> IO.write(output)
      {output, _status} -> Mix.raise(output)
    end
  end
end

TelixirLocalHex.main(System.argv())
