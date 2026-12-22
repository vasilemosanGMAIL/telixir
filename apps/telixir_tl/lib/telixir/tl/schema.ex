defmodule Telixir.TL.Schema.Combinator do
  @moduledoc """
  One parsed TL combinator: a constructor (under `---types---`) or a function.

  `id` is the explicit `#id`, or `crc` when the definition has none. `result` is the result
  type as written; `result_type` is the same, parsed.
  """

  @enforce_keys [:name, :id, :crc, :kind, :params, :result, :result_type]
  defstruct [:name, :id, :crc, :kind, :params, :result, :result_type, generics: []]

  @type t :: %__MODULE__{
          name: String.t(),
          id: non_neg_integer(),
          crc: non_neg_integer(),
          kind: :constructor | :function,
          params: [Telixir.TL.Schema.Param.t()],
          result: String.t(),
          result_type: Telixir.TL.Schema.type(),
          generics: [String.t()]
        }
end

defmodule Telixir.TL.Schema.Param do
  @moduledoc """
  One combinator parameter. `flag` is `{flags_field, bit}` for `field:flags.N?Type`.
  """

  @enforce_keys [:name, :type]
  defstruct [:name, :type, :flag]

  @type t :: %__MODULE__{
          name: String.t(),
          type: Telixir.TL.Schema.type(),
          flag: nil | {String.t(), non_neg_integer()}
        }
end

defmodule Telixir.TL.Schema do
  @moduledoc """
  Parses TL schema text into combinators, and generates encoders and decoders at compile time.

  ## Code generation

      defmodule MyApp.Api do
        @moduledoc "API objects."
        use Telixir.TL.Schema, file: "telegram_api.tl", layer: 232
      end

  Options for `use Telixir.TL.Schema`:

    * `:file` - schema path, relative to the calling file. Recompiles when it changes.
    * `:source` - schema text, instead of `:file`.
    * `:layer` - API layer; generates `layer/0` when given.
    * `:skip` - combinator names to leave out (for example tool-specific helpers).
    * `:gzip` - decode `gzip_packed` wherever an object is expected (default `false`).

  The calling module gets `encode/1`, `encode_bare/1`, `decode/1`, `decode!/1` and
  `decode_result/2`; see `Telixir.TL.Api` for their contracts.

  This file holds the parser and the code generator together on purpose: modules that
  `use Telixir.TL.Schema` depend on it at compile time, and keeping it free of dependencies on other
  project files keeps that edge out of the `xref` compile-connected graph.
  """

  alias Telixir.TL.Schema.Codegen
  alias Telixir.TL.Schema.Combinator
  alias Telixir.TL.Schema.Param

  @builtin_types %{
    "int" => :int,
    "long" => :long,
    "double" => :double,
    "int128" => :int128,
    "int256" => :int256,
    "string" => :string,
    "bytes" => :bytes,
    "true" => true,
    "Bool" => :bool,
    "#" => :flags
  }

  @typedoc "A parameter type."
  @type type ::
          :int
          | :long
          | :double
          | :int128
          | :int256
          | :string
          | :bytes
          | true
          | :bool
          | :flags
          | {:vector, :boxed | :bare, type()}
          | {:boxed, String.t()}
          | {:bare, String.t()}
          | {:generic, String.t()}

  @doc """
  Generates the encoders and decoders for a schema. See the module documentation for options.
  """
  defmacro __using__(opts) do
    {source, resource} = read_source(opts, __CALLER__)
    combinators = parse!(source)
    Codegen.module_body(combinators, resource, opts)
  end

  @doc """
  Parses TL schema text.

  Comments, builtin declarations (`int ? = Int;`, `vector {t:Type} # [ t ] = Vector t;`) and
  blank lines are dropped. Every combinator gets an `id`: the explicit `#id` when present,
  otherwise the CRC32 of its normalised text, which is always stored in `crc`.

  ## Examples

      iex> [c] = Telixir.TL.Schema.parse!("inputPeerUser#dde8a54c user_id:long access_hash:long = InputPeer;")
      iex> {c.name, c.id, c.kind, Enum.map(c.params, & &1.name)}
      {"inputPeerUser", 0xDDE8A54C, :constructor, ["user_id", "access_hash"]}

  """
  @spec parse!(String.t()) :: [Combinator.t()]
  def parse!(text) when is_binary(text) do
    {combinators, _section} =
      text
      |> strip_comments()
      |> String.split(";")
      |> Enum.flat_map_reduce(:constructor, &parse_chunk/2)

    combinators
  end

  @doc """
  Returns the CRC32 id of a combinator from its definition text, per the TL spec.

  The text is normalised first: `#id` is removed, `{X:Type}` loses its braces, `Vector<T>`
  becomes `Vector T`, `bytes` becomes `string`, and `flags.N?true` parameters are dropped.

  ## Examples

      iex> Telixir.TL.Schema.crc32("inputPeerUser user_id:long access_hash:long = InputPeer")
      0xDDE8A54C

  """
  @spec crc32(String.t()) :: non_neg_integer()
  def crc32(definition) when is_binary(definition) do
    definition
    |> String.split()
    |> Enum.flat_map(&normalise_token/1)
    |> Enum.join(" ")
    |> :erlang.crc32()
  end

  # Runs at compile time only; the path comes from the `use Telixir.TL.Schema` call in our own
  # source.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_source(opts, caller) do
    case Keyword.fetch(opts, :file) do
      {:ok, file} ->
        dir = Path.dirname(caller.file)
        path = Path.expand(file, dir)
        {File.read!(path), path}

      :error ->
        {Keyword.fetch!(opts, :source), nil}
    end
  end

  defp strip_comments(text) do
    text
    |> String.split("\n")
    |> Enum.map_join("\n", &strip_comment/1)
  end

  defp strip_comment(line) do
    [code | _comment] = String.split(line, "//", parts: 2)
    code
  end

  defp parse_chunk(chunk, section) do
    {lines, new_section} =
      chunk
      |> String.split("\n", trim: true)
      |> Enum.flat_map_reduce(section, &section_line/2)

    tokens =
      lines
      |> Enum.join(" ")
      |> String.split()

    case tokens do
      [] -> {[], new_section}
      tokens -> {parse_combinator(tokens, new_section), new_section}
    end
  end

  defp section_line(line, section) do
    case String.trim(line) do
      "---functions---" -> {[], :function}
      "---types---" -> {[], :constructor}
      code -> {[code], section}
    end
  end

  defp parse_combinator(tokens, kind) do
    {lhs, ["=" | result]} = Enum.split_while(tokens, &(&1 != "="))
    [head | args] = lhs

    if Enum.all?(args, &arg_token?/1) do
      [build_combinator(head, args, result, kind)]
    else
      []
    end
  end

  defp arg_token?(token), do: String.contains?(token, ":")

  defp build_combinator(head, args, result, kind) do
    {name, explicit_id} = split_head(head)
    {generic_args, param_args} = Enum.split_with(args, &String.starts_with?(&1, "{"))
    generics = Enum.map(generic_args, &generic_name/1)

    crc =
      [name | args]
      |> Enum.concat(["=" | result])
      |> Enum.join(" ")
      |> crc32()

    result_text = Enum.join(result, " ")

    %Combinator{
      name: name,
      id: explicit_id || crc,
      crc: crc,
      kind: kind,
      generics: generics,
      params: Enum.map(param_args, &parse_param(&1, generics)),
      result: result_text,
      result_type: parse_type(result_text, generics)
    }
  end

  defp split_head(head) do
    case String.split(head, "#") do
      [name, hex] -> {name, String.to_integer(hex, 16)}
      [name] -> {name, nil}
    end
  end

  defp generic_name(token) do
    [name, _type] =
      token
      |> String.trim("{")
      |> String.trim("}")
      |> String.split(":")

    name
  end

  defp parse_param(token, generics) do
    [name, type] = String.split(token, ":", parts: 2)

    case String.split(type, "?") do
      [condition, inner] ->
        %Param{name: name, type: parse_type(inner, generics), flag: parse_flag(condition)}

      [plain] ->
        %Param{name: name, type: parse_type(plain, generics), flag: nil}
    end
  end

  defp parse_flag(condition) do
    [field, bit] = String.split(condition, ".")
    {field, String.to_integer(bit)}
  end

  defp parse_type("!" <> generic, _generics), do: {:generic, generic}
  defp parse_type("%" <> bare, _generics), do: {:bare, bare}

  defp parse_type("Vector<" <> inner, generics), do: {:vector, :boxed, item_type(inner, generics)}
  defp parse_type("vector<" <> inner, generics), do: {:vector, :bare, item_type(inner, generics)}

  defp parse_type(type, generics) do
    cond do
      Map.has_key?(@builtin_types, type) -> Map.fetch!(@builtin_types, type)
      type in generics -> {:generic, type}
      boxed_name?(type) -> {:boxed, type}
      true -> {:bare, type}
    end
  end

  defp item_type(inner, generics) do
    inner
    |> String.trim_trailing(">")
    |> parse_type(generics)
  end

  defp boxed_name?(type) do
    <<first::utf8, _rest::binary>> =
      type
      |> String.split(".")
      |> List.last()

    first in ?A..?Z
  end

  defp normalise_token(token) do
    cond do
      String.contains?(token, "#") and not String.contains?(token, ":") ->
        [name, _id] = String.split(token, "#")
        [name]

      String.match?(token, ~r/^\w+:flags\d*\.\d+\?true$/) ->
        []

      true ->
        [normalise_type_text(token)]
    end
  end

  defp normalise_type_text(token) do
    token
    |> String.replace(["{", "}", ">"], "")
    |> String.replace("<", " ")
    |> String.replace(~r/(?<=[:?])bytes\b/, "string")
  end
end

defmodule Telixir.TL.Schema.Codegen do
  @moduledoc false
  # Builds the quoted body of a module that does `use Telixir.TL.Schema`.
  #
  # Generated shape, per combinator `c` (constructors and functions alike):
  #
  #   def __object__(<<c.id::little-32, rest::binary>>), do: decode_c(rest)
  #   defp decode_c(<<leading fixed-size fields..., rest::binary>>) -> {%{_: :c, ...}, rest}
  #   defp encode_object(:c, %{required fields} = object) -> iodata
  #   def __result__(:f, request, binary) -> result of function `f` (only when not an object)
  #
  # Fixed-size fields are matched (or built) together in one binary pattern; strings, vectors
  # and objects go through `Telixir.TL.Binary` or a nested `__object__/1` call.

  alias Telixir.TL.Schema.Codegen.Decoder
  alias Telixir.TL.Schema.Codegen.Encoder
  alias Telixir.TL.Schema.Combinator
  alias Telixir.TL.Schema.Param

  # Module names as atoms, not aliases: an alias would make this file depend on those modules,
  # and every `use Telixir.TL.Schema` compile-time edge would then count as "compile-connected" in
  # xref.
  @codec :"Elixir.Telixir.TL.Codec"
  @decode_error :"Elixir.Telixir.TL.DecodeError"

  @builtin_names ~w(int long double string bytes int128 int256 vector true boolFalse boolTrue)
  @gzip_packed 0x3072CFA1
  # The most keys the runtime keeps in a flat map (MAP_SMALL_MAP_LIMIT).
  @max_flat_keys 32

  @spec module_body([Combinator.t()], String.t() | nil, keyword()) :: Macro.t()
  def module_body(combinators, resource, opts) do
    skip = (opts[:skip] || []) ++ @builtin_names
    selected = Enum.reject(combinators, &(&1.name in skip))
    ensure_unique_ids!(selected)
    ctx = %{bare: bare_decoders(selected), gzip: opts[:gzip] || false}

    items =
      List.flatten([
        resource_ast(resource),
        layer_ast(opts[:layer]),
        encode_api_ast(),
        decode_api_ast(selected),
        Decoder.object_asts(selected, ctx),
        Enum.map(selected, &Decoder.decoder_ast(&1, ctx)),
        Enum.map(selected, &Encoder.encoder_ast/1),
        Encoder.fallback_ast(),
        Encoder.fields_ast(selected),
        result_asts(selected, ctx)
      ])

    {:__block__, [], items}
  end

  @doc "Converts a schema name to an atom."
  @spec atom(String.t()) :: atom()
  # Runs at compile time only, on the vendored schema: the set of atoms is fixed by the schema.
  # sobelow_skip ["DOS.StringToAtom"]
  def atom(text) do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    String.to_atom(text)
  end

  @doc """
  Whether `combinator` keeps its flag-only (`true`) fields as one list under `:flags`: the
  constructors whose map would otherwise pass 32 keys.

  Up to 32 keys the runtime keeps a map flat (one key tuple shared by every map the literal
  builds); past that it builds a hash map, hashing every key on every decode. For `user`
  (52 keys) and `channel` (53) that was most of the decoding time; with their 30 or so
  `true` flags grouped they're flat again (`bench/tl_large_maps.exs`).
  """
  @spec grouped?(Combinator.t()) :: boolean()
  def grouped?(%Combinator{kind: :constructor, params: params}),
    do: map_keys(params) > @max_flat_keys

  def grouped?(%Combinator{}), do: false

  @doc """
  Whether a grouped constructor's map is still past 32 keys (`message`, `channelFull`, ...),
  so it's built from a constant template with only its present fields put in.
  """
  @spec templated?(Combinator.t()) :: boolean()
  def templated?(%Combinator{params: params} = combinator) do
    trues = Enum.count(params, &(&1.type == true))
    grouped?(combinator) and map_keys(params) - trues + 1 > @max_flat_keys
  end

  # `_` and every field but the flag words.
  defp map_keys(params), do: 1 + Enum.count(params, &(&1.type != :flags))

  @doc "Name of the private function that decodes `combinator` after its id."
  @spec decoder_name(Combinator.t()) :: atom()
  def decoder_name(%Combinator{name: name}), do: atom("decode " <> name)

  @doc """
  Pairs each parameter with the variable holding its value. All parameters of one flags word
  share that word's variable, which is named `_flags` when no field reads it.
  """
  @spec fields([Param.t()]) :: [{Param.t(), Macro.t()}]
  def fields(params) do
    used = for %Param{flag: {word, _bit}} <- params, do: word

    words =
      for %Param{type: :flags, name: name} <- params, into: %{} do
        var_name = if name in used, do: :flags, else: :_flags
        {name, Macro.unique_var(var_name, __MODULE__)}
      end

    Enum.map(params, &{&1, field_var(&1, words)})
  end

  @doc "The flags word variable for `param`, from the result of `fields/1`."
  @spec word_var(Param.t(), [{Param.t(), Macro.t()}]) :: Macro.t()
  def word_var(%Param{flag: {word, _bit}}, fields) do
    Enum.find_value(fields, fn
      {%Param{type: :flags, name: ^word}, var} -> var
      _other -> nil
    end)
  end

  defp field_var(%Param{type: :flags, name: name}, words), do: Map.fetch!(words, name)
  defp field_var(%Param{}, _words), do: Macro.unique_var(:value, __MODULE__)

  defp ensure_unique_ids!(combinators) do
    duplicates =
      combinators
      |> Enum.group_by(& &1.id, & &1.name)
      |> Enum.filter(fn {_id, names} -> length(names) > 1 end)

    if duplicates != [] do
      raise ArgumentError, "duplicate TL ids (use :skip): #{inspect(duplicates)}"
    end
  end

  defp bare_decoders(combinators) do
    by_name = Map.new(combinators, &{&1.name, decoder_name(&1)})

    combinators
    |> Enum.filter(&(&1.kind == :constructor))
    |> Enum.group_by(& &1.result)
    |> Enum.flat_map(fn
      {type, [single]} -> [{type, decoder_name(single)}]
      {_type, _many} -> []
    end)
    |> Map.new()
    |> Map.merge(by_name)
  end

  defp resource_ast(nil), do: []
  defp resource_ast(path), do: quote(do: @external_resource(unquote(path)))

  defp layer_ast(nil), do: []

  defp layer_ast(layer) do
    quote do
      @doc "The API layer this schema describes."
      @spec layer() :: unquote(layer)
      def layer, do: unquote(layer)
    end
  end

  defp encode_api_ast do
    quote do
      @typedoc "A TL object: a map with the constructor or function name under `:_`."
      @type object :: %{required(:_) => atom(), optional(atom()) => term()}

      @doc """
      Encodes an object or function call (a map with the name under `:_`) to iodata, constructor
      id first. Optional fields may be left out; flag words are computed. Raises
      `ArgumentError` when a required field is missing.
      """
      @spec encode(object()) :: nonempty_list(iodata())
      def encode(%{_: name} = object), do: encode_object(name, object)

      @doc "Encodes `object` without its constructor id (as a bare type)."
      @spec encode_bare(object()) :: binary()
      def encode_bare(object), do: unquote(@codec).encode_bare(__MODULE__, object)
    end
  end

  defp decode_api_ast(combinators) do
    quote do
      @doc """
      Decodes exactly one boxed object. `Bool` decodes to `true`/`false`; absent optional
      fields decode to `nil` (or `false` for flag-only fields, which the constructors past 32
      keys list under `:flags` instead).
      """
      @spec decode(binary()) ::
              {:ok, object() | boolean()} | {:error, unquote(@decode_error).t()}
      def decode(binary), do: unquote(@codec).decode(__MODULE__, binary)

      @doc "Like `decode/1`, but raises `Telixir.TL.DecodeError`."
      @spec decode!(binary()) :: object() | boolean()
      def decode!(binary), do: unquote(@codec).decode!(__MODULE__, binary)

      @doc """
      Decodes one boxed object at the start of `binary` and returns the bytes after it, for
      data followed by padding (for example the encrypted answers of the auth key exchange).
      """
      @spec decode_prefix(binary()) ::
              {:ok, object() | boolean(), binary()} | {:error, unquote(@decode_error).t()}
      def decode_prefix(binary), do: unquote(@codec).decode_prefix(__MODULE__, binary)

      unquote(decode_result_ast())

      @doc false
      def __names__, do: unquote(Enum.map(combinators, &atom(&1.name)))
    end
  end

  defp decode_result_ast do
    quote do
      @doc """
      Decodes the result of calling `request` (the function object that was sent). Needed
      because some results, such as `Vector<long>`, can't be decoded without knowing the
      function.
      """
      @spec decode_result(object(), binary()) ::
              {:ok, term()} | {:error, unquote(@decode_error).t()}
      def decode_result(request, binary),
        do: unquote(@codec).decode_result(__MODULE__, request, binary)

      @doc "Like `decode_result/2`, but raises `Telixir.TL.DecodeError`."
      @spec decode_result!(object(), binary()) :: term()
      def decode_result!(request, binary),
        do: unquote(@codec).decode_result!(__MODULE__, request, binary)
    end
  end

  defp result_asts(combinators, ctx) do
    special =
      for %Combinator{kind: :function} = function <- combinators,
          ast = result_clause(function, ctx),
          do: ast

    [gzip_result_ast(ctx.gzip), special, default_result_ast()]
  end

  defp gzip_result_ast(false), do: quote(do: @doc(false))

  defp gzip_result_ast(true) do
    quote do
      @doc false
      def __result__(name, request, <<unquote(@gzip_packed)::little-32, _packed::binary>> = bin),
        do: unquote(@codec).gunzip_object(bin, &__result__(name, request, &1))
    end
  end

  defp default_result_ast,
    do: quote(do: def(__result__(_name, _request, binary), do: __object__(binary)))

  defp result_clause(%Combinator{result_type: {:generic, generic}} = function, _ctx) do
    %Param{name: field} = Enum.find(function.params, &(&1.type == {:generic, generic}))
    request = {:%{}, [], [{atom(field), quote(do: %{_: inner} = query)}]}

    quote do
      def __result__(unquote(atom(function.name)), unquote(request), binary),
        do: __result__(inner, query, binary)
    end
  end

  defp result_clause(%Combinator{result_type: {:vector, _boxing, _item} = type} = function, ctx) do
    binary = quote(do: binary)
    call = Decoder.call(type, ctx)
    body = call.(binary)

    quote do
      def __result__(unquote(atom(function.name)), _request, unquote(binary)), do: unquote(body)
    end
  end

  defp result_clause(_function, _ctx), do: nil
end

defmodule Telixir.TL.Schema.Codegen.Decoder do
  @moduledoc false
  # Decoding half of the generated code: the `__object__/1` dispatch and one private decoder
  # per combinator.

  alias Telixir.TL.Schema.Codegen
  alias Telixir.TL.Schema.Combinator
  alias Telixir.TL.Schema.Param

  @binary :"Elixir.Telixir.TL.Binary"
  @codec :"Elixir.Telixir.TL.Codec"

  @bool_true 0x997275B5
  @bool_false 0xBC799737
  @gzip_packed 0x3072CFA1

  @specs %{
    int: quote(do: little - signed - 32),
    long: quote(do: little - signed - 64),
    double: quote(do: little - float - 64),
    flags: quote(do: little - unsigned - 32)
  }

  @primitives %{
    int: :decode_int!,
    long: :decode_long!,
    double: :decode_double!,
    int128: :decode_int128!,
    int256: :decode_int256!,
    string: :decode_string!,
    bytes: :decode_string!,
    bool: :decode_bool!
  }

  @doc """
  The `__object__/1` clauses (one per combinator, plus Bool, gzip and errors), and `known?/1`
  over the same constructor ids.
  """
  @spec object_asts([Combinator.t()], map()) :: [Macro.t()]
  def object_asts(combinators, ctx) do
    List.flatten([
      bool_ast(),
      gzip_ast(ctx.gzip),
      Enum.map(combinators, &dispatch_ast/1),
      unknown_ast(),
      known_ast(combinators, ctx.gzip)
    ])
  end

  # One guard on a map literal rather than a clause per id: Telixir.TL.Api has well over a
  # thousand
  # constructors, and compile time is a budget.
  defp known_ast(combinators, gzip?) do
    gzip = if gzip?, do: [@gzip_packed], else: []
    ids = [@bool_true, @bool_false | gzip] ++ Enum.map(combinators, & &1.id)
    known_ids = Map.from_keys(ids, true)
    known = Macro.escape(known_ids)

    quote do
      @doc """
      Whether `binary` starts with the constructor id of something `decode/1` reads (an
      object, a function call, or `Bool`), without decoding it: a cheap test for bytes that may
      belong to another schema.
      """
      @spec known?(binary()) :: boolean()
      def known?(<<id::little-32, _rest::binary>>) when is_map_key(unquote(known), id), do: true
      def known?(_binary), do: false
    end
  end

  @doc "The private decoder of one combinator, returning `{map, rest}`."
  @spec decoder_ast(Combinator.t(), map()) :: Macro.t()
  def decoder_ast(%Combinator{} = combinator, ctx) do
    fields = Codegen.fields(combinator.params)
    grouped? = Codegen.grouped?(combinator)

    # A grouped constructor reads its `true` flags into one list (value_ast/3), not a
    # variable each.
    steps =
      for field <- fields,
          step = step(field, fields, ctx),
          not (grouped? and elem(step, 0) == :flag),
          do: step

    {head, body, rest} = render(steps)
    value = value_ast(combinator, fields, grouped?)

    quote do
      defp unquote(Codegen.decoder_name(combinator))(unquote(head)) do
        unquote_splicing(body)
        {unquote(value), unquote(rest)}
      end
    end
  end

  @doc "A function from a binary AST to an AST decoding one `type` value as `{value, rest}`."
  @spec call(Telixir.TL.Schema.type(), map()) :: (Macro.t() -> Macro.t())
  def call(type, _ctx) when is_map_key(@primitives, type) do
    fun = Map.fetch!(@primitives, type)
    &quote(do: unquote(@binary).unquote(fun)(unquote(&1)))
  end

  def call({:vector, boxing, item}, ctx) do
    fun = if boxing == :boxed, do: :decode_vector!, else: :decode_bare_vector!
    kind = kind(item, ctx)
    &quote(do: unquote(@binary).unquote(fun)(unquote(&1), unquote(kind)))
  end

  def call({:bare, name}, ctx) do
    decoder = bare!(name, ctx)
    &quote(do: unquote(decoder)(unquote(&1)))
  end

  def call(_object, _ctx), do: &quote(do: __object__(unquote(&1)))

  defp bool_ast do
    quote do
      @doc false
      def __object__(<<unquote(@bool_true)::little-32, rest::binary>>), do: {true, rest}
      def __object__(<<unquote(@bool_false)::little-32, rest::binary>>), do: {false, rest}
    end
  end

  defp gzip_ast(false), do: []

  defp gzip_ast(true) do
    quote do
      def __object__(<<unquote(@gzip_packed)::little-32, _packed::binary>> = binary),
        do: unquote(@codec).gunzip_object(binary, &__object__/1)
    end
  end

  defp dispatch_ast(%Combinator{id: id} = combinator) do
    quote do
      def __object__(<<unquote(id)::little-32, rest::binary>>),
        do: unquote(Codegen.decoder_name(combinator))(rest)
    end
  end

  defp unknown_ast do
    quote do
      def __object__(<<id::little-32, _rest::binary>>), do: unquote(@codec).unknown!(id)
      def __object__(_binary), do: unquote(@binary).malformed!()
    end
  end

  defp step({%Param{type: :flags}, var}, _fields, _ctx), do: {:fixed, var, @specs.flags}

  defp step({%Param{flag: nil, type: type}, var}, _fields, _ctx) when is_map_key(@specs, type),
    do: {:fixed, var, Map.fetch!(@specs, type)}

  defp step({%Param{flag: nil, type: type}, var}, _fields, ctx), do: {:call, var, call(type, ctx)}

  defp step({%Param{flag: {_word, bit}, type: true} = param, var}, fields, _ctx),
    do: {:flag, var, Codegen.word_var(param, fields), Bitwise.bsl(1, bit)}

  defp step({%Param{flag: {_word, bit}, type: type} = param, var}, fields, ctx),
    do: {:cond, var, Codegen.word_var(param, fields), Bitwise.bsl(1, bit), call(type, ctx)}

  defp render(steps) do
    case Enum.chunk_by(steps, &(elem(&1, 0) == :fixed)) do
      [[{:fixed, _var, _spec} | _more] = fixed | others] ->
        rest = Macro.unique_var(:rest, __MODULE__)
        {body, last} = Enum.flat_map_reduce(others, rest, &render_group/2)
        {binary_ast(fixed, rest), body, last}

      others ->
        input = Macro.unique_var(:binary, __MODULE__)
        {body, last} = Enum.flat_map_reduce(others, input, &render_group/2)
        {input, body, last}
    end
  end

  defp render_group([{:fixed, _var, _spec} | _more] = fixed, rest) do
    next = Macro.unique_var(:rest, __MODULE__)
    {[quote(do: unquote(binary_ast(fixed, next)) = unquote(rest))], next}
  end

  defp render_group(steps, rest), do: Enum.map_reduce(steps, rest, &render_step/2)

  defp render_step({:call, var, call}, rest) do
    next = Macro.unique_var(:rest, __MODULE__)
    {quote(do: {unquote(var), unquote(next)} = unquote(call.(rest))), next}
  end

  defp render_step({:flag, var, word, mask}, rest),
    do: {quote(do: unquote(var) = :erlang.band(unquote(word), unquote(mask)) != 0), rest}

  defp render_step({:cond, var, word, mask, call}, rest) do
    next = Macro.unique_var(:rest, __MODULE__)

    ast =
      quote do
        {unquote(var), unquote(next)} =
          if :erlang.band(unquote(word), unquote(mask)) == 0,
            do: {nil, unquote(rest)},
            else: unquote(call.(rest))
      end

    {ast, next}
  end

  defp binary_ast(fixed, rest) do
    tail = [quote(do: unquote(rest) :: binary)]

    segments =
      List.foldr(fixed, tail, fn {:fixed, var, spec}, acc -> [segment(var, spec) | acc] end)

    {:<<>>, [], segments}
  end

  defp segment(var, spec), do: quote(do: unquote(var) :: unquote(spec))

  defp value_ast(combinator, fields, false), do: map_ast(combinator.name, fields)

  defp value_ast(combinator, fields, true) do
    flags = flags_ast(fields)

    if Codegen.templated?(combinator),
      do: template_ast(combinator.name, fields, flags),
      else: grouped_map_ast(combinator.name, fields, flags)
  end

  defp map_ast(name, fields) do
    pairs =
      for {%Param{type: type, name: key}, var} <- fields,
          type != :flags,
          do: {Codegen.atom(key), var}

    {:%{}, [], [{:_, Codegen.atom(name)} | pairs]}
  end

  # The fields of a grouped constructor that stay keys: all but the flag words and `true`s.
  defp kept(fields),
    do: Enum.reject(fields, fn {%Param{type: type}, _var} -> type in [:flags, true] end)

  # The `true` flags that are set, in schema order: one call per flag word, each with the word
  # masked to its `true` bits and a literal map of bit => name, the later words' flags as its
  # tail. Only the set bits are visited at runtime (Telixir.TL.Codec.set_flags/3).
  defp flags_ast(fields) do
    ensure_bit_order!(fields)

    fields
    |> flag_words()
    |> Enum.reverse()
    |> Enum.reduce([], &word_flags_ast(&1, &2, fields))
  end

  defp flag_words(fields),
    do: for({%Param{type: :flags, name: name}, var} <- fields, do: {name, var})

  defp word_flags_ast({word, var}, tail, fields) do
    names = word_names(fields, word)

    if names == %{} do
      tail
    else
      mask =
        names
        |> Map.keys()
        |> Enum.reduce(0, &Bitwise.bor/2)

      masked = quote(do: :erlang.band(unquote(var), unquote(mask)))
      names = Macro.escape(names)
      quote(do: unquote(@codec).set_flags(unquote(masked), unquote(names), unquote(tail)))
    end
  end

  defp word_names(fields, word) do
    for {%Param{type: true, flag: {^word, bit}, name: name}, _var} <- fields,
        into: %{},
        do: {Bitwise.bsl(1, bit), Codegen.atom(name)}
  end

  # set_flags/3 lists the flags in bit order, word by word; the decoded list is documented in
  # schema order. True for every grouped constructor of layer 232; a schema where it isn't
  # fails the build rather than changing the order.
  defp ensure_bit_order!(fields) do
    words = for {name, _var} <- flag_words(fields), do: name

    order =
      for {%Param{type: true, flag: {word, bit}}, _var} <- fields,
          do: {Enum.find_index(words, &(&1 == word)), bit}

    if order != Enum.sort(order) do
      raise ArgumentError, "flag-only fields out of bit order: #{inspect(order)}"
    end
  end

  defp grouped_map_ast(name, fields, flags) do
    pairs = for {%Param{name: key}, var} <- kept(fields), do: {Codegen.atom(key), var}
    {:%{}, [], [{:_, Codegen.atom(name)}, {:flags, flags} | pairs]}
  end

  # Still past 32 keys: a constant map with every key at its default, and what was read
  # merged in once. A literal with variables would hash all of its keys again on every decode.
  # The required fields and the flags go in a small (flat) map literal, the optional ones that
  # were there are put in it: putting each into the constant map instead copies a path of the
  # hash map every time. The puts go through Telixir.TL.Codec, because a chain of `case` rebinding
  # one
  # map, 30 or more deep, makes the compiler's type checker take minutes.
  defp template_ast(name, fields, flags) do
    kept = kept(fields)
    acc = Macro.unique_var(:map, __MODULE__)
    required = for {%Param{name: key, flag: nil}, var} <- kept, do: {Codegen.atom(key), var}
    start = quote(do: unquote(acc) = unquote({:%{}, [], [{:flags, flags} | required]}))

    template =
      name
      |> template(kept)
      |> Macro.escape()

    last = quote(do: :maps.merge(unquote(template), unquote(acc)))
    {:__block__, [], [start | present_asts(kept, acc)] ++ [last]}
  end

  defp template(name, kept) do
    defaults = for {%Param{name: key}, _var} <- kept, do: {Codegen.atom(key), nil}
    Map.new([{:_, Codegen.atom(name)}, {:flags, []} | defaults])
  end

  defp present_asts(kept, acc) do
    for {%Param{name: key, flag: {_word, _bit}}, var} <- kept do
      key = Codegen.atom(key)
      call = quote(do: unquote(@codec).put_present(unquote(acc), unquote(key), unquote(var)))
      quote(do: unquote(acc) = unquote(call))
    end
  end

  defp kind(type, _ctx) when is_map_key(@primitives, type), do: type

  defp kind({:bare, name}, ctx) do
    decoder = bare!(name, ctx)
    {:&, [], [{:/, [], [{decoder, [], nil}, 1]}]}
  end

  defp kind({:vector, _boxing, _item} = type, _ctx),
    do: raise(ArgumentError, "unsupported nested vector #{inspect(type)}")

  defp kind(_object, _ctx), do: quote(do: &__object__/1)

  defp bare!(name, ctx) do
    case Map.fetch(ctx.bare, name) do
      {:ok, decoder} -> decoder
      :error -> raise ArgumentError, "no single constructor for bare type #{name}"
    end
  end
end

defmodule Telixir.TL.Schema.Codegen.Encoder do
  @moduledoc false
  # Encoding half of the generated code: one `encode_object/2` clause per combinator.

  alias Telixir.TL.Schema.Codegen
  alias Telixir.TL.Schema.Combinator
  alias Telixir.TL.Schema.Param

  @binary :"Elixir.Telixir.TL.Binary"
  @codec :"Elixir.Telixir.TL.Codec"

  @specs %{
    int: quote(do: little - signed - 32),
    long: quote(do: little - signed - 64),
    double: quote(do: little - float - 64),
    flags: quote(do: little - unsigned - 32)
  }

  @primitives %{
    int128: :encode_int128,
    int256: :encode_int256,
    string: :encode_string,
    bytes: :encode_string,
    bool: :encode_bool
  }

  @vector_kinds [:int, :long, :double, :int128, :int256, :string, :bytes, :bool]

  @doc "The `encode_object/2` clause of one combinator, returning iodata."
  @spec encoder_ast(Combinator.t()) :: Macro.t()
  def encoder_ast(%Combinator{} = combinator) do
    object = Macro.unique_var(:object, __MODULE__)
    fields = Codegen.fields(combinator.params)
    prelude = optional_asts(combinator, fields, object) ++ word_asts(fields)
    id = {:segment, quote(do: unquote(combinator.id) :: little - 32)}
    parts = merge([id | Enum.flat_map(fields, &part/1)])
    head = head(fields, object)

    quote do
      defp encode_object(unquote(Codegen.atom(combinator.name)), unquote(head)) do
        unquote_splicing(prelude)
        unquote(parts)
      end
    end
  end

  @doc """
  `__fields__/1`: for each name, its required and optional field names (flag words count as
  optional: the encoder computes them, and ignores them if given), and the fields that take a
  TL object (`:one`) or a list of them (`:many`); `:error` for an unknown name. For `Telixir.TL.Check`. One map literal, not a
  clause per combinator: a clause each doubled `Telixir.TL.Api`'s compile time (22 s to 50 s), a
  literal is stored once.
  """
  @spec fields_ast([Combinator.t()]) :: Macro.t()
  def fields_ast(combinators) do
    fields = Map.new(combinators, &{Codegen.atom(&1.name), field_names(&1)})
    literal = Macro.escape(fields)

    quote do
      @doc false
      @spec __fields__(atom()) ::
              {[atom()], [atom()], %{atom() => :one | :many}} | :error
      def __fields__(name), do: Map.get(unquote(literal), name, :error)
    end
  end

  defp field_names(%Combinator{params: params} = combinator) do
    if Codegen.grouped?(combinator) do
      trues = for %Param{type: true, name: name} <- params, do: Codegen.atom(name)
      {required(params), [:flags | optional(params) -- trues], objects(params)}
    else
      {required(params), optional(params), objects(params)}
    end
  end

  defp required(params) do
    for %Param{flag: nil, type: type, name: name} <- params,
        type != :flags,
        do: Codegen.atom(name)
  end

  defp optional(params) do
    for %Param{flag: flag, type: type, name: name} <- params,
        flag != nil or type == :flags,
        do: Codegen.atom(name)
  end

  defp objects(params) do
    for %Param{type: type, name: name} <- params,
        kind = object_kind(type),
        kind != nil,
        into: %{},
        do: {Codegen.atom(name), kind}
  end

  # A field that takes a TL object (a map), or a vector of them.
  defp object_kind({kind, _name}) when kind in [:boxed, :bare, :generic], do: :one
  defp object_kind({:vector, _boxing, item}), do: if(object_kind(item) == :one, do: :many)
  defp object_kind(_primitive), do: nil

  @doc "The last `encode_object/2` clause: unknown names and missing required fields."
  @spec fallback_ast() :: Macro.t()
  def fallback_ast do
    quote do
      defp encode_object(name, _object) do
        raise ArgumentError,
              "cannot encode #{inspect(name)}: unknown name or a required field is missing"
      end
    end
  end

  defp head(fields, object) do
    required =
      for {%Param{flag: nil, type: type, name: key}, var} <- fields,
          type != :flags,
          do: {Codegen.atom(key), var}

    optional? = Enum.any?(fields, &match?({%Param{flag: {_word, _bit}}, _var}, &1))

    case {required, optional?} do
      {[], false} -> Macro.unique_var(:_object, __MODULE__)
      {[], true} -> object
      {pairs, false} -> {:%{}, [], pairs}
      {pairs, true} -> quote(do: unquote({:%{}, [], pairs}) = unquote(object))
    end
  end

  defp optional_asts(combinator, fields, object) do
    if Codegen.grouped?(combinator),
      do: grouped_optional_asts(combinator, fields, object),
      else: optional_asts(fields, object)
  end

  defp optional_asts(fields, object) do
    for {%Param{flag: {_word, _bit}, name: name}, var} <- fields,
        do: quote(do: unquote(var) = Map.get(unquote(object), unquote(Codegen.atom(name))))
  end

  # A grouped constructor's `true` flags come from its `:flags` list.
  defp grouped_optional_asts(combinator, fields, object) do
    set = Macro.unique_var(:flags, __MODULE__)
    known = for {%Param{type: true, name: name}, _var} <- fields, do: Codegen.atom(name)
    name = Codegen.atom(combinator.name)

    read =
      quote(
        do: unquote(set) = unquote(@codec).flags!(unquote(object), unquote(known), unquote(name))
      )

    values =
      for {%Param{flag: {_word, _bit}, name: key, type: type}, var} <- fields do
        key = Codegen.atom(key)

        if type == true,
          do: quote(do: unquote(var) = :lists.member(unquote(key), unquote(set))),
          else: quote(do: unquote(var) = Map.get(unquote(object), unquote(key)))
      end

    [read | values]
  end

  defp word_asts(fields) do
    for {%Param{type: :flags, name: name}, var} <- fields do
      bits = for {%Param{flag: {^name, bit}} = param, field} <- fields, do: bit(param, field, bit)
      word = Enum.reduce(bits, 0, &quote(do: :erlang.bor(unquote(&2), unquote(&1))))
      quote(do: unquote(var) = unquote(word))
    end
  end

  defp bit(%Param{type: true}, field, bit),
    do: quote(do: if(unquote(field), do: unquote(Bitwise.bsl(1, bit)), else: 0))

  defp bit(%Param{}, field, bit),
    do: quote(do: if(unquote(field) == nil, do: 0, else: unquote(Bitwise.bsl(1, bit))))

  defp part({%Param{type: :flags}, var}), do: [{:segment, segment(var, @specs.flags)}]
  defp part({%Param{flag: {_word, _bit}, type: true}, _var}), do: []

  defp part({%Param{flag: nil, type: type}, var}) when is_map_key(@specs, type),
    do: [{:segment, segment(var, Map.fetch!(@specs, type))}]

  defp part({%Param{flag: nil, type: type}, var}), do: [{:iodata, value(type, var)}]

  defp part({%Param{type: type}, var}) do
    value = value(type, var)
    [{:iodata, quote(do: if(unquote(var) == nil, do: [], else: unquote(value)))}]
  end

  defp segment(var, spec), do: quote(do: unquote(var) :: unquote(spec))

  defp value(type, var) when is_map_key(@specs, type),
    do: {:<<>>, [], [segment(var, Map.fetch!(@specs, type))]}

  defp value(type, var) when is_map_key(@primitives, type) do
    fun = Map.fetch!(@primitives, type)
    quote(do: unquote(@binary).unquote(fun)(unquote(var)))
  end

  defp value({:vector, boxing, item}, var) do
    fun = if boxing == :boxed, do: :encode_vector, else: :encode_bare_vector
    quote(do: unquote(@binary).unquote(fun)(unquote(var), unquote(kind(item))))
  end

  defp value({:bare, _name}, var), do: quote(do: encode_bare(unquote(var)))
  defp value(_object, var), do: quote(do: encode(unquote(var)))

  defp kind(type) when type in @vector_kinds, do: type
  defp kind({:bare, _name}), do: quote(do: &encode_bare/1)
  defp kind(_object), do: quote(do: &encode/1)

  defp merge(parts) do
    parts
    |> Enum.chunk_by(&(elem(&1, 0) == :segment))
    |> Enum.map(&merge_chunk/1)
  end

  defp merge_chunk([{:segment, _ast} | _more] = segments),
    do: {:<<>>, [], Enum.map(segments, &elem(&1, 1))}

  defp merge_chunk([{:iodata, ast}]), do: ast
  defp merge_chunk(iodata), do: Enum.map(iodata, &elem(&1, 1))
end
