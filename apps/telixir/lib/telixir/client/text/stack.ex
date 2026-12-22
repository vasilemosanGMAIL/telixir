defmodule Telixir.Client.Text.Stack do
  @moduledoc """
  The open entities while parsing Markdown or HTML: a list of frames, innermost first, each
  `{kind, attrs, children}` with its children in reverse. The bottom frame is `:root`.
  Adjacent text is merged as it's added.
  """

  alias Telixir.Client.Text.Tree

  @type frame :: {atom(), map(), Tree.tree()}
  @type t :: [frame(), ...]

  @doc "An empty stack."
  @spec new() :: t()
  def new, do: [{:root, %{}, []}]

  @doc "Adds `node` to the innermost frame."
  @spec emit(t(), Tree.tree_node()) :: t()
  def emit([{kind, attrs, children} | outer], node),
    do: [{kind, attrs, add(children, node)} | outer]

  defp add([{:text, previous} | rest], {:text, text}), do: [{:text, previous <> text} | rest]
  defp add(children, node), do: [node | children]

  @doc "Opens a `kind` frame."
  @spec open(t(), atom(), map()) :: t()
  def open(stack, kind, attrs \\ %{}), do: [{kind, attrs, []} | stack]

  @doc "Closes the innermost frame into an entity node of its parent."
  @spec close(t()) :: t()
  def close([{kind, attrs, children} | outer]),
    do: emit(outer, {kind, attrs, Enum.reverse(children)})

  @doc """
  Drops the innermost frame but keeps what it holds, between the texts `opening` and `closing`
  (an opening `[` that turned out not to be a link, say).
  """
  @spec unwrap(t(), String.t(), String.t()) :: t()
  def unwrap([{_kind, _attrs, children} | outer], opening, closing) do
    nodes = [{:text, opening} | Enum.reverse([{:text, closing} | children])]
    Enum.reduce(nodes, outer, &emit(&2, &1))
  end

  @doc "Moves the innermost frame's children into its parent, dropping the frame."
  @spec dissolve(t()) :: t()
  def dissolve([{_kind, _attrs, children} | outer]) do
    in_order = Enum.reverse(children)
    Enum.reduce(in_order, outer, &emit(&2, &1))
  end

  @doc "The innermost frame's kind."
  @spec top(t()) :: atom()
  def top([{kind, _attrs, _children} | _outer]), do: kind

  @doc "The innermost frame's attrs."
  @spec attrs(t()) :: map()
  def attrs([{_kind, attrs, _children} | _outer]), do: attrs

  @doc "Replaces the innermost frame's attrs."
  @spec put_attrs(t(), map()) :: t()
  def put_attrs([{kind, _attrs, children} | outer], attrs), do: [{kind, attrs, children} | outer]

  @doc "Whether a `kind` frame is open."
  @spec open?(t(), atom()) :: boolean()
  def open?(stack, kind), do: List.keymember?(stack, kind, 0)

  @doc "Drops a trailing newline from the innermost frame's text (a code block's last line)."
  @spec trim_newline(t()) :: t()
  def trim_newline([{kind, attrs, [{:text, text} | rest]} | outer]) when text != "" do
    trimmed =
      case :binary.last(text) do
        ?\n -> binary_part(text, 0, byte_size(text) - 1)
        _other -> text
      end

    [{kind, attrs, [{:text, trimmed} | rest]} | outer]
  end

  def trim_newline(stack), do: stack

  @doc "The tree of a stack whose only frame left is the root."
  @spec tree(t()) :: Tree.tree()
  def tree([{:root, _attrs, children}]), do: Enum.reverse(children)
end
