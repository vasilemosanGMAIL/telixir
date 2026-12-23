# Checks what a release publishes besides the code: the docs of the four packages, and the version.
#
#     elixir tools/release_check.exs           # any time, before the tag exists too
#     elixir tools/release_check.exs v0.3.0    # for that tag: the changelog must have a date
#
# It builds the docs of each package from its own mix.exs, as `mix hex.publish docs` does, and checks
# that every link inside them, to each other and to this repository leads to something that exists.
# Links to a tag that doesn't exist yet are checked against the files here. Nothing is published, and
# links to other sites aren't followed.
defmodule Telixir.ReleaseCheck do
  @moduledoc false

  @root Path.expand("..", __DIR__)
  @repository "https://github.com/vasilemosanGMAIL/telixir/"
  @packages ~w(telixir_tl telixir_mtproto telixir telixir_test)
  # Shown by both GitHub and ExDoc, which finds the page of a relative link by its file name.
  @pages ~w(README.md CHANGELOG.md CONTRIBUTING.md SECURITY.md)

  def run(args) do
    tag = List.first(args)
    version = version("mix.exs")
    out = Path.join(System.tmp_dir!(), "telixir_docs_#{System.pid()}")

    try do
      sites = Map.new(@packages, &{&1, build(&1, out)})
      files = MapSet.new(repository_files())
      known = %{version: version, files: files, sites: sites}

      report(
        versions(version) ++
          tag(tag, version) ++
          changelog(tag, version) ++
          install_examples(version) ++
          pins(version) ++
          markdown(known) ++
          Enum.flat_map(@packages, &site(&1, known)),
        sites
      )
    after
      File.rm_rf!(out)
    end
  end

  defp report([], sites) do
    pages = sites |> Map.values() |> Enum.map(&map_size/1) |> Enum.sum()
    IO.puts("Release check: #{pages} pages of docs, the version and the changelog are fine.")
  end

  defp report(problems, _sites) do
    for problem <- Enum.uniq(problems), do: IO.puts(:stderr, "  - " <> problem)
    IO.puts(:stderr, "Release check: #{length(Enum.uniq(problems))} problem(s).")
    System.halt(1)
  end

  # --- versions -------------------------------------------------------------------------------

  defp version(file) do
    [_all, version] = Regex.run(~r/^\s+(?:@version|version:) "([^"]+)"/m, read(file))
    version
  end

  defp versions(version) do
    for package <- @packages,
        file = "apps/#{package}/mix.exs",
        (other = version(file)) != version,
        do: "#{file} has version #{other}, the root mix.exs #{version}"
  end

  defp tag(nil, _version), do: []

  defp tag(tag, version) do
    head = git(["rev-parse", "HEAD"])

    wrong = if tag == "v#{version}", do: [], else: ["the tag is #{tag}, the version #{version}"]

    elsewhere =
      case git(["rev-parse", "--verify", "--quiet", "refs/tags/#{tag}^{commit}"]) do
        "" -> []
        ^head -> []
        _other -> ["the tag #{tag} is on another commit: check that one out first"]
      end

    # The README says so until the first release.
    early =
      if read("README.md") =~ "Not on Hex yet",
        do: ["README.md still says \"Not on Hex yet\""],
        else: []

    wrong ++ elsewhere ++ early
  end

  # The newest entry is this version's: "## 0.3.0 — unreleased" until the tag, then a date.
  defp changelog(tag, version) do
    case Regex.run(~r/^## (\d\S*) — (.+)$/m, read("CHANGELOG.md")) do
      [_all, ^version, date] -> release_date(tag, date)
      [_all, other, _date] -> ["CHANGELOG.md starts with #{other}, the version is #{version}"]
      nil -> ["CHANGELOG.md has no entry like \"## #{version} — unreleased\""]
    end
  end

  defp release_date(nil, "unreleased"), do: []

  defp release_date(_tag, date) do
    case Date.from_iso8601(date) do
      {:ok, _date} -> []
      {:error, _reason} -> ["CHANGELOG.md: \"#{date}\" is not a release date (2026-12-31)"]
    end
  end

  # "~> 0.3" would take 0.4 too, which may change the API.
  defp install_examples(version) do
    %{major: major, minor: minor} = Version.parse!(version)
    wanted = "~> #{major}.#{minor}.0"

    for file <- markdown_files(),
        [_all, package, found] <-
          Regex.scan(~r/\{:(telixir\w*),\s*"(~>[^"]*)"/, read(file)),
        found != wanted,
        do: "#{file}: {:#{package}, \"#{found}\"} should be \"#{wanted}\""
  end

  # A README that says to pin a package names this version.
  defp pins(version) do
    for package <- @packages,
        file = "apps/#{package}/README.md",
        [_all, found] <- Regex.scan(~r/"== ([^"]+)"/, read(file)),
        found != version,
        do: "#{file}: \"== #{found}\" should be \"== #{version}\""
  end

  # --- links in the Markdown files, as GitHub shows them -------------------------------------

  defp markdown(known) do
    for file <- markdown_files(),
        [_all, link] <- Regex.scan(~r/\]\(([^)\s]+)\)/, without_code(read(file))),
        problem <- markdown_link(file, link, known),
        do: "#{file}: #{problem}"
  end

  defp markdown_link(file, @repository <> _path = link, known),
    do: repository_link(link, known, file)

  defp markdown_link(file, link, known) do
    cond do
      link =~ ~r/^(\w+:|#)/ -> []
      package_readme?(file) -> ["#{link} is relative: hex.pm and ExDoc need the full URL"]
      true -> relative_link(file, link, known)
    end
  end

  defp relative_link(file, link, known) do
    [path | _anchor] = String.split(link, "#", parts: 2)
    target = file |> Path.dirname() |> Path.join(path) |> normal()

    cond do
      not in_repository?(target, known) ->
        ["#{link} doesn't exist"]

      Path.basename(target) == "README.md" and target != "README.md" and page?(file) ->
        ["#{link} leads to the main README on HexDocs: use the full URL"]

      true ->
        []
    end
  end

  defp package_readme?(file), do: file =~ ~r{^apps/\w+/README\.md$}
  defp page?(file), do: file in @pages or String.starts_with?(file, "guides/")

  defp without_code(text),
    do: Regex.replace(~r/^\s*```.*?^\s*```|(`+)[^\n]*?\1(?!\])/ms, text, "")

  # --- links in the built docs ---------------------------------------------------------------

  defp build(package, out) do
    dir = Path.join(out, package)
    IO.puts("Building the docs of #{package}")

    {log, status} =
      System.cmd("mix", ["docs", "--warnings-as-errors", "--formatter", "html", "--output", dir],
        cd: Path.join([@root, "apps", package]),
        stderr_to_stdout: true
      )

    if status != 0, do: raise("mix docs failed for #{package}:\n#{log}")

    for path <- Path.wildcard(Path.join(dir, "**")), File.regular?(path), into: %{} do
      {Path.relative_to(path, dir), page(path)}
    end
  end

  # A page's links and anchors.
  defp page(path) do
    if Path.extname(path) == ".html" do
      html = File.read!(path)
      %{links: attributes(html, "href") ++ attributes(html, "src"), ids: attributes(html, "id")}
    else
      %{links: [], ids: []}
    end
  end

  defp attributes(html, name) do
    for [_all, value] <- Regex.scan(~r/\s#{name}="([^"]*)"/, html), uniq: true do
      value
      |> String.replace("&amp;", "&")
      |> String.replace("&quot;", "\"")
      |> String.replace("&#39;", "'")
      |> String.replace("&lt;", "<")
      |> String.replace("&gt;", ">")
    end
  end

  defp site(package, known) do
    for {name, %{links: links}} <- known.sites[package],
        link <- links,
        problem <- site_link(link, package, name, known),
        do: "docs of #{package}, #{name}: #{problem}"
  end

  defp site_link(@repository <> _path = link, _package, _name, known),
    do: repository_link(link, known, "docs")

  defp site_link("https://hexdocs.pm/telixir" <> _rest = link, _package, _name, known) do
    %{path: "/" <> path, fragment: fragment} = URI.parse(link)
    [package | rest] = String.split(path, "/", trim: true)

    case {known.sites, rest} do
      {%{^package => site}, []} -> anchor(link, site, "index.html", fragment)
      {%{^package => site}, rest} -> anchor(link, site, Path.join(rest), fragment)
      _no_such_package -> ["#{link}: no such package"]
    end
  end

  # hexdocs.pm adds this one (the list of versions).
  defp site_link("docs_config.js", _package, _name, _known), do: []

  defp site_link(link, package, name, known) do
    case URI.parse(link) do
      %{scheme: nil, host: nil, path: path, fragment: fragment} ->
        target = if path in [nil, ""], do: name, else: normal(URI.decode(path))
        anchor(link, known.sites[package], target, fragment)

      _another_site ->
        []
    end
  end

  defp anchor(link, site, target, fragment) do
    case site do
      %{^target => %{ids: ids}} ->
        anchor = fragment && URI.decode(fragment)
        if anchor in [nil, "" | ids], do: [], else: ["#{link}: no such anchor"]

      _missing ->
        ["#{link} doesn't exist"]
    end
  end

  # --- links to this repository --------------------------------------------------------------

  # Files at this version's tag (which may not exist yet) or on main, with a line that's there.
  defp repository_link(@repository <> rest = link, %{version: version} = known, _from) do
    case Regex.run(~r{^(?:blob|tree)/([^/]+)/([^#?]*)(?:\?[^#]*)?(?:#(.*))?$}, rest) do
      [_all, ref, path | line] when ref == "main" or ref == "v" <> version ->
        repository_file(link, URI.decode(path), line, known)

      [_all, ref | _path] ->
        ["#{link} is at #{ref}, not v#{version} or main"]

      # Issues, releases and other pages that aren't files.
      nil ->
        []
    end
  end

  defp repository_link(_link, _known, _from), do: []

  defp repository_file(link, path, line, known) do
    cond do
      path != normal(path) -> ["#{link}: \"..\" in a link to the repository"]
      not in_repository?(path, known) -> ["#{link} doesn't exist"]
      beyond_end?(path, line) -> ["#{link}: the file is shorter"]
      true -> []
    end
  end

  defp beyond_end?(path, ["L" <> line]) do
    lines = path |> read() |> String.split("\n") |> length()
    String.to_integer(line) > lines
  end

  defp beyond_end?(_path, _no_line), do: false

  defp in_repository?(path, %{files: files}) do
    path = String.trim_trailing(path, "/")
    path in files or Enum.any?(files, &String.starts_with?(&1, path <> "/"))
  end

  # --- files ---------------------------------------------------------------------------------

  defp repository_files do
    ["ls-files", "--cached", "--others", "--exclude-standard"]
    |> git()
    |> String.split("\n", trim: true)
    |> Enum.filter(&File.exists?(Path.join(@root, &1)))
  end

  defp markdown_files do
    for file <- repository_files(),
        Path.extname(file) == ".md",
        not String.starts_with?(file, "."),
        do: file
  end

  # "guides/../bench/x.md" as "bench/x.md".
  defp normal(path), do: path |> Path.expand("/") |> Path.relative_to("/")

  defp read(file), do: @root |> Path.join(file) |> File.read!()

  defp git(args) do
    {output, _status} = System.cmd("git", args, cd: @root)
    String.trim(output)
  end
end

Telixir.ReleaseCheck.run(System.argv())
