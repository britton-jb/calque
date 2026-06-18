# calque Elixir extractor — emits one FuncSig JSON record per def/defp/defdelegate.
#
# Invoked by the Go scorer as:  elixir extract_ex.exs <root>   with newline-
# separated file paths on stdin. Output: a JSON array of {file,qualname,name,line,
# n_lines,strings,writes,reads,ret_keys,calls,consts,decl_consts,delegates} — the
# same interchange the go/ast extractor produces. Extraction only: the Go side
# computes the name stem and scores, so the signal logic lives in one place per
# concern.
#
# Elixir's own Code.string_to_quoted is the robust way to parse Elixir, and the
# elixir toolchain is already present wherever the target code is built — which is
# why the Go binary shells out here for .ex/.exs targets rather than embedding a
# parser (the same pattern as the python3 path for .py).
#
# Channel mapping (Elixir idiom -> the cross-language FuncSig signal):
#   strings     binary literals >= 4 chars (what it SAYS)
#   writes      map/struct UPDATE keys, %{x | k: v} (what it MUTATES)
#   reads       no-paren field access paths, v.a.b (derivation inputs)
#   ret_keys    keys of the tail map/struct literal (what it HANDS BACK)
#   calls       called function leaf names, local and remote (what it leans on)
#   consts      referenced module attributes @foo (Elixir's named constants)
#   decl_consts module attributes DEFINED in the file (@foo value)
#   delegates   defdelegate (forwards to a wrapped impl — an adapter)
defmodule CalqueExtract do
  # Module attributes that are reserved Elixir directives, not domain constants.
  @reserved ~w(moduledoc doc typedoc shortdoc spec type typep opaque callback
               macrocallback impl behaviour behavior derive enforce_keys
               after_compile before_compile on_definition on_load compile
               external_resource dialyzer deprecated vsn optional_callbacks
               tag moduletag describetag)a

  # Atoms that are operators / special forms — never recorded as called functions
  # (mirrors the python3 path emitting calls only from real ast.Call nodes).
  @non_calls ~w(= == != === !== < > <= >= + - * / ++ -- <> .. ..// =~ | || && and or
                not ! in when -> <- :: & ^ @ ... |> % {} %{} <<>> __block__
                __aliases__ if unless case cond for with try receive fn quote unquote
                unquote_splicing raise throw reraise)a

  def run(root, paths) do
    records = Enum.flat_map(paths, &extract(&1, root))
    IO.write(encode(records))
  end

  defp extract(path, root) do
    with {:ok, src} <- File.read(path),
         {:ok, ast} <- Code.string_to_quoted(src, token_metadata: true) do
      rel = Path.relative_to(path, root)
      decl = file_decl_consts(ast)

      ast
      |> collect([])
      |> Enum.map(&Map.merge(&1, %{file: rel, decl_consts: decl}))
    else
      _ -> []
    end
  end

  # --- structural walk: find defmodule prefixes and the def forms inside ---

  defp collect({:defmodule, _, [name_ast, [do: body]]}, prefix),
    do: collect(body, prefix ++ [module_name(name_ast)])

  defp collect({:__block__, _, exprs}, prefix),
    do: Enum.flat_map(exprs, &collect(&1, prefix))

  defp collect({:def, _, args}, prefix), do: List.wrap(func_record(args, prefix))
  defp collect({:defp, _, args}, prefix), do: List.wrap(func_record(args, prefix))
  defp collect({:defdelegate, _, args}, prefix), do: List.wrap(delegate_record(args, prefix))
  defp collect(_, _), do: []

  defp module_name({:__aliases__, _, parts}),
    do: parts |> Enum.map(&to_string/1) |> Enum.join(".")

  defp module_name(other), do: to_string(Macro.to_string(other))

  # --- one record per function clause ---

  defp func_record(args, prefix) do
    head = args |> hd() |> unwrap_when()

    case fun_name_arity(head) do
      nil ->
        nil

      {name, arity, line} ->
        body = body_of(args)
        acc = scan(body, new_acc())

        %{
          qualname: qualname(prefix, name, arity),
          name: to_string(name),
          line: line,
          n_lines: n_lines(args, line),
          strings: sorted(acc.strings),
          writes: sorted(acc.writes),
          reads: sorted(acc.reads),
          ret_keys: body |> ret_keys() |> Enum.uniq() |> Enum.sort(),
          calls: sorted(acc.calls),
          consts: sorted(acc.consts),
          delegates: false
        }
    end
  end

  defp delegate_record(args, prefix) do
    head = args |> hd() |> unwrap_when()

    case fun_name_arity(head) do
      nil ->
        nil

      {name, arity, line} ->
        %{
          qualname: qualname(prefix, name, arity),
          name: to_string(name),
          line: line,
          n_lines: 1,
          strings: [],
          writes: [],
          reads: [],
          ret_keys: [],
          calls: [],
          consts: [],
          delegates: true
        }
    end
  end

  defp qualname(prefix, name, arity), do: "#{Enum.join(prefix, ".")}.#{name}/#{arity}"

  defp unwrap_when({:when, _, [head, _guard]}), do: head
  defp unwrap_when(head), do: head

  defp fun_name_arity({name, meta, params}) when is_atom(name) and is_list(params),
    do: {name, length(params), line_of(meta)}

  defp fun_name_arity({name, meta, ctx}) when is_atom(name) and (is_nil(ctx) or is_atom(ctx)),
    do: {name, 0, line_of(meta)}

  defp fun_name_arity(_), do: nil

  defp body_of(args) do
    case List.last(args) do
      kw when is_list(kw) -> if Keyword.keyword?(kw), do: Keyword.get(kw, :do), else: nil
      _ -> nil
    end
  end

  defp line_of(meta), do: Keyword.get(meta, :line, 0)

  defp n_lines(args, line), do: max(max_line(args, line) - line + 1, 1)

  defp max_line(ast, init) do
    {_, m} =
      Macro.prewalk(ast, init, fn
        {_, meta, _} = node, acc when is_list(meta) -> {node, max(acc, Keyword.get(meta, :line, acc))}
        node, acc -> {node, acc}
      end)

    m
  end

  # --- file-scope module-attribute definitions (@foo value) ---

  defp file_decl_consts(ast) do
    {_, names} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:@, _, [{name, _, val}]} = node, acc when is_atom(name) ->
          if is_list(val) and val != [] and name not in @reserved,
            do: {node, MapSet.put(acc, to_string(name))},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    names |> MapSet.to_list() |> Enum.sort()
  end

  # --- ret_keys: keys of the tail expression's map/struct literal ---

  defp ret_keys(body) do
    case tail_expr(body) do
      {:%{}, _, kvs} -> map_keys(kvs)
      {:%, _, [_aliases, {:%{}, _, kvs}]} -> map_keys(kvs)
      _ -> []
    end
  end

  defp tail_expr({:__block__, _, exprs}) when exprs != [], do: List.last(exprs)
  defp tail_expr(other), do: other

  # The update form (%{x | k: v}) is a write, not a returned shape.
  defp map_keys([{:|, _, _}]), do: []
  defp map_keys(kvs) when is_list(kvs),
    do: for({k, _v} <- kvs, is_atom(k) or is_binary(k), do: key_str(k))

  defp map_keys(_), do: []

  defp key_str(k) when is_atom(k), do: to_string(k)
  defp key_str(k) when is_binary(k), do: k

  # --- signal walk over a function body ---

  defp new_acc,
    do: %{strings: MapSet.new(), writes: MapSet.new(), reads: MapSet.new(), calls: MapSet.new(), consts: MapSet.new()}

  defp scan(nil, acc), do: acc

  defp scan(bin, acc) when is_binary(bin) do
    t = String.trim(bin)
    if String.length(t) >= 4, do: add(acc, :strings, t), else: acc
  end

  defp scan(list, acc) when is_list(list), do: Enum.reduce(list, acc, &scan/2)

  # dot form: a remote/qualified call (args) or a no-paren field read (v.a.b).
  defp scan({{:., _, [recv, fld]}, meta, dargs}, acc) when is_atom(fld) do
    cond do
      is_list(dargs) and dargs != [] ->
        acc |> add(:calls, to_string(fld)) |> scan_into(recv) |> scan_into(dargs)

      Keyword.get(meta, :no_parens, false) ->
        acc = case read_path({{:., [], [recv, fld]}, meta, dargs}) do
          nil -> acc
          p -> add(acc, :reads, p)
        end

        scan_into(acc, recv)

      true ->
        # foo.bar() — a zero-arg call
        acc |> add(:calls, to_string(fld)) |> scan_into(recv)
    end
  end

  # map/struct update: %{base | k: v} — the keys are writes.
  defp scan({:%{}, _, [{:|, _, [base, kvs]}]}, acc) when is_list(kvs) do
    acc = Enum.reduce(kvs, acc, fn
      {k, _v}, a when is_atom(k) or is_binary(k) -> add(a, :writes, key_str(k))
      _, a -> a
    end)

    acc |> scan_into(base) |> scan_into(Enum.map(kvs, fn {_k, v} -> v end))
  end

  # module attribute: a reference (@foo) is a const-use; a definition (@foo val)
  # only contributes its value (it is collected file-wide as decl_consts).
  defp scan({:@, _, [{name, _, ctx}]}, acc) when is_atom(name) do
    cond do
      name in @reserved -> acc
      is_list(ctx) -> scan_into(acc, ctx)
      true -> add(acc, :consts, to_string(name))
    end
  end

  # local call / operator / special form: only real function leaves are recorded.
  defp scan({name, _meta, args}, acc) when is_atom(name) and is_list(args) do
    acc = if callable?(name), do: add(acc, :calls, to_string(name)), else: acc
    scan_into(acc, args)
  end

  defp scan({a, _meta, b}, acc), do: acc |> scan_into(a) |> scan_into(b)
  defp scan({a, b}, acc), do: acc |> scan_into(a) |> scan_into(b)
  defp scan(_other, acc), do: acc

  defp scan_into(acc, node), do: scan(node, acc)

  defp callable?(name) do
    s = Atom.to_string(name)

    name not in @non_calls and
      not String.starts_with?(s, "sigil_") and
      Regex.match?(~r/^[a-z_][a-zA-Z0-9_]*[?!]?$/, s)
  end

  # Dotted field-access path with the base variable dropped (mirrors the python3
  # _attr_path): v.terrain.height -> "terrain.height". nil when the chain does not
  # bottom out at a plain variable (e.g. a module alias or a call).
  defp read_path(node) do
    case collect_fields(node, []) do
      {:ok, [_ | _] = fields} -> fields |> Enum.map(&to_string/1) |> Enum.join(".")
      _ -> nil
    end
  end

  defp collect_fields({{:., _, [recv, fld]}, _meta, []}, acc) when is_atom(fld),
    do: collect_fields(recv, [fld | acc])

  defp collect_fields({var, _, ctx}, acc) when is_atom(var) and (is_atom(ctx) or is_nil(ctx)),
    do: {:ok, acc}

  defp collect_fields(_, _), do: :error

  defp add(acc, key, val), do: Map.update!(acc, key, &MapSet.put(&1, val))
  defp sorted(set), do: set |> MapSet.to_list() |> Enum.sort()

  # --- minimal JSON encoder (no external deps) ---

  defp encode(records), do: ["[", records |> Enum.map(&encode_record/1) |> Enum.intersperse(","), "]"]

  defp encode_record(r) do
    fields = [
      {"file", json(r.file)},
      {"qualname", json(r.qualname)},
      {"name", json(r.name)},
      {"line", Integer.to_string(r.line)},
      {"n_lines", Integer.to_string(r.n_lines)},
      {"strings", json_list(r.strings)},
      {"writes", json_list(r.writes)},
      {"reads", json_list(r.reads)},
      {"ret_keys", json_list(r.ret_keys)},
      {"calls", json_list(r.calls)},
      {"consts", json_list(r.consts)},
      {"decl_consts", json_list(r.decl_consts)},
      {"delegates", to_string(r.delegates)}
    ]

    ["{", fields |> Enum.map(fn {k, v} -> [json(k), ":", v] end) |> Enum.intersperse(","), "}"]
  end

  defp json_list(xs), do: ["[", xs |> Enum.map(&json/1) |> Enum.intersperse(","), "]"]

  defp json(s) when is_binary(s),
    do: ["\"", s |> :unicode.characters_to_list() |> Enum.map(&esc_char/1), "\""]

  defp esc_char(?"), do: "\\\""
  defp esc_char(?\\), do: "\\\\"
  defp esc_char(?\n), do: "\\n"
  defp esc_char(?\r), do: "\\r"
  defp esc_char(?\t), do: "\\t"
  defp esc_char(c) when c < 0x20, do: :io_lib.format("\\u~4.16.0b", [c])
  defp esc_char(c), do: <<c::utf8>>
end

root =
  case System.argv() do
    [r | _] -> r
    _ -> "."
  end

paths =
  :stdio
  |> IO.stream(:line)
  |> Enum.flat_map(&String.split(&1, ~r/\s+/, trim: true))

CalqueExtract.run(root, paths)
