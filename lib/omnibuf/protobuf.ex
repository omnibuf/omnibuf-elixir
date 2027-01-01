defmodule OmniBuf.Protobuf do
  @moduledoc """
  Tier 2: Direct OmniBuf v1 serialization and deserialization for standard
  `elixir-protobuf` (`use Protobuf`) message structs using `__message_props__/0`.
  """

  alias OmniBuf.{Codec, Error, SchemaMeta, Wire}
  alias OmniBuf.Plugin.Editions

  @doc """
  Encodes a standard `elixir-protobuf` struct into OmniBuf wire bytes, returning
  `{:ok, binary}` or `{:error, %OmniBuf.Error{}}`.
  Pass `self_describing: true` to prepend Field #0 `SchemaMeta`.
  """
  @spec try_encode(struct(), keyword()) :: {:ok, binary()} | {:error, Error.t()}
  def try_encode(%mod{} = msg, opts \\ []) do
    case try_encode_iodata(msg, mod, opts) do
      {:ok, iodata} -> {:ok, IO.iodata_to_binary(iodata)}
      {:error, _} = err -> err
    end
  end

  @doc """
  Encodes a standard `elixir-protobuf` struct into OmniBuf wire bytes.
  Pass `self_describing: true` to prepend Field #0 `SchemaMeta`.
  """
  @spec encode(struct(), keyword()) :: binary()
  def encode(%_{} = msg, opts \\ []) do
    case try_encode(msg, opts) do
      {:ok, bin} -> bin
      {:error, %Error{message: err_msg}} -> raise ArgumentError, err_msg
    end
  end

  @doc """
  Encodes a standard `elixir-protobuf` struct into OmniBuf iodata.
  """
  @spec encode_iodata(struct(), module(), keyword()) :: iodata()
  def encode_iodata(msg, mod, opts \\ []) do
    case try_encode_iodata(msg, mod, opts) do
      {:ok, iodata} -> iodata
      {:error, %Error{message: err_msg}} -> raise ArgumentError, err_msg
    end
  end

  defp try_encode_iodata(msg, mod, opts) do
    props = mod.__message_props__()
    body = encode_fields(msg, props, 0)

    if Keyword.get(opts, :self_describing, false) do
      {:ok, [SchemaMeta.encode_field(schema_meta(mod)), body]}
    else
      {:ok, body}
    end
  catch
    {:omnibuf_encode_error, reason, err_msg} ->
      Error.parse(reason, err_msg)
  end

  @doc """
  Decodes OmniBuf wire bytes into a fresh `elixir-protobuf` struct of `mod` (replace mode).

  Options:
  - `:max_depth` - max container depth (default `32`, capped at `32`)
  - `:max_elements` - max cumulative collection elements (default `4_194_304`)
  - `:max_message_bytes` - max packet byte size (default `64 MiB`)
  """
  @spec decode(binary(), module(), keyword()) :: {:ok, struct()} | {:error, Error.t()}
  def decode(bin, mod, opts \\ []) when is_binary(bin) and is_atom(mod) and is_list(opts) do
    with {:ok, budget} <- Wire.new_budget(opts) do
      if byte_size(bin) > budget.max_message_bytes do
        Error.parse(
          :message_too_large,
          "packet size #{byte_size(bin)} exceeds #{budget.max_message_bytes}"
        )
      else
        case decode_into(bin, default_struct(mod), mod, 0, budget) do
          {:ok, msg, _budget} -> {:ok, msg}
          {:error, _} = err -> err
        end
      end
    end
  end

  @doc """
  Returns an `elixir-protobuf` struct of `mod` with all explicit-presence fields
  set to `nil` (absent), even when those fields declare non-zero defaults.
  """
  @spec empty(module()) :: struct()
  def empty(mod) when is_atom(mod) do
    props = mod.__message_props__()
    base = struct(mod)

    Enum.reduce(props.field_props, base, fn {_fnum, fp}, acc ->
      if fp.oneof == nil and explicit_presence_field?(props.syntax, fp) do
        Map.put(acc, fp.name_atom, nil)
      else
        acc
      end
    end)
  end

  @doc """
  Reads `field` from an `elixir-protobuf` struct, resolving absent (`nil`)
  explicit-presence scalar and enum fields to their declared default (or
  closed-enum first enumerator / type zero value).
  """
  @spec get_field(struct(), atom()) :: term()
  def get_field(%mod{} = msg, field) when is_atom(field) do
    props = mod.__message_props__()

    case Map.fetch(props.field_tags, field) do
      {:ok, fnum} ->
        fp = Map.fetch!(props.field_props, fnum)

        case fp.oneof do
          nil ->
            case Map.get(msg, fp.name_atom) do
              nil -> resolve_pb_absent_default(fp)
              val -> normalize_pb_field_value(fp, val)
            end

          idx ->
            {oneof_key, _} = Enum.find(props.oneof, fn {_k, i} -> i == idx end)

            case Map.get(msg, oneof_key) do
              {^field, val} when not is_nil(val) -> normalize_pb_field_value(fp, val)
              _ -> resolve_pb_absent_default(fp)
            end
        end

      :error ->
        Map.get(msg, field)
    end
  end

  @doc """
  Returns `true` if `field` is present (non-nil) on `msg`.
  """
  @spec has_field?(struct(), atom()) :: boolean()
  def has_field?(%mod{} = msg, field) when is_atom(field) do
    props = mod.__message_props__()

    case Map.fetch(props.field_tags, field) do
      {:ok, fnum} ->
        fp = Map.fetch!(props.field_props, fnum)

        case fp.oneof do
          nil ->
            Map.get(msg, fp.name_atom) != nil

          idx ->
            {oneof_key, _} = Enum.find(props.oneof, fn {_k, i} -> i == idx end)
            match?({^field, val} when not is_nil(val), Map.get(msg, oneof_key))
        end

      :error ->
        Map.get(msg, field) != nil
    end
  end

  @doc """
  Merges OmniBuf wire bytes onto an existing `elixir-protobuf` struct (merge mode).
  """
  @spec merge(struct(), binary(), keyword()) :: {:ok, struct()} | {:error, Error.t()}
  def merge(%mod{} = existing, bin, opts \\ []) when is_binary(bin) and is_list(opts) do
    with {:ok, budget} <- Wire.new_budget(opts) do
      if byte_size(bin) > budget.max_message_bytes do
        Error.parse(
          :message_too_large,
          "packet size #{byte_size(bin)} exceeds #{budget.max_message_bytes}"
        )
      else
        case decode_into(bin, existing, mod, 0, budget) do
          {:ok, msg, _budget} -> {:ok, msg}
          {:error, _} = err -> err
        end
      end
    end
  end

  @doc """
  Builds an `OmniBuf.SchemaMeta` from an `elixir-protobuf` module's `__message_props__/0`.
  """
  @spec schema_meta(module(), MapSet.t(), non_neg_integer()) :: SchemaMeta.t()
  def schema_meta(mod, visited \\ MapSet.new(), depth \\ 1) do
    visited = MapSet.put(visited, mod)
    props = mod.__message_props__()
    allow_children? = depth + 2 <= Wire.max_depth()

    {fields, children} =
      Enum.reduce(props.field_props, {%{}, %{}}, fn {fnum, fp}, {f_acc, c_acc} ->
        f_acc = Map.put(f_acc, fnum, fp.name)

        c_acc =
          cond do
            not allow_children? ->
              c_acc

            fp.map? ->
              entry_props = fp.type.__message_props__()
              val_fp = Map.fetch!(entry_props.field_props, 2)

              if val_fp.embedded? and not MapSet.member?(visited, val_fp.type) do
                Map.put(c_acc, fnum, schema_meta(val_fp.type, visited, depth + 2))
              else
                c_acc
              end

            fp.embedded? and not MapSet.member?(visited, fp.type) ->
              Map.put(c_acc, fnum, schema_meta(fp.type, visited, depth + 2))

            true ->
              c_acc
          end

        {f_acc, c_acc}
      end)

    type_name = mod |> Module.split() |> List.last()
    %SchemaMeta{type_name: type_name, fields: fields, children: children}
  end

  # ---------------------------------------------------------------------------
  # Encoding
  # ---------------------------------------------------------------------------

  defp encode_fields(msg, props, depth) do
    if depth > Wire.max_depth() do
      throw(
        {:omnibuf_encode_error, :max_depth_exceeded,
         "max container depth #{Wire.max_depth()} exceeded"}
      )
    end

    oneof_names = Map.new(props.oneof, fn {name, idx} -> {idx, name} end)

    Enum.map(props.ordered_tags, fn fnum ->
      fp = Map.fetch!(props.field_props, fnum)

      case fp.oneof do
        nil ->
          val = Map.get(msg, fp.name_atom)
          encode_field(fp, val, explicit_presence_field?(props.syntax, fp), depth)

        idx ->
          oneof_key = Map.fetch!(oneof_names, idx)

          case Map.get(msg, oneof_key) do
            {fname, val} when fname == fp.name_atom -> encode_field(fp, val, true, depth)
            _ -> []
          end
      end
    end)
  end

  defp explicit_presence_field?(_syntax, %{proto3_optional?: true}), do: true
  defp explicit_presence_field?(:proto3, _fp), do: false
  defp explicit_presence_field?(_syntax, %{repeated?: true}), do: false
  defp explicit_presence_field?(_syntax, %{map?: true}), do: false
  defp explicit_presence_field?(_syntax, %{optional?: true}), do: true
  defp explicit_presence_field?(_syntax, %{required?: true}), do: true
  defp explicit_presence_field?(_syntax, _fp), do: false

  defp encode_field(%{map?: true} = fp, val, _explicit?, depth) do
    case val do
      m when is_map(m) and map_size(m) > 0 ->
        if depth + 1 > Wire.max_depth() do
          throw(
            {:omnibuf_encode_error, :max_depth_exceeded,
             "max container depth #{Wire.max_depth()} exceeded"}
          )
        end

        entry_props = fp.type.__message_props__()
        key_fp = Map.fetch!(entry_props.field_props, 1)
        val_fp = Map.fetch!(entry_props.field_props, 2)
        kt = pb_wire_type(key_fp)
        vt = pb_wire_type(val_fp)

        sorted = sort_pb_map_entries(Map.to_list(m), key_fp.type)

        entries =
          Enum.map(sorted, fn {k, v} ->
            [encode_pb_element(key_fp, k, depth + 1), encode_pb_element(val_fp, v, depth + 1)]
          end)

        [
          Wire.encode_tag(fp.fnum, 14),
          Wire.encode_length_prefixed([<<kt, vt>>, Wire.encode_varint(length(sorted)), entries])
        ]

      _ ->
        []
    end
  end

  defp encode_field(%{repeated?: true} = fp, val, _explicit?, depth) do
    case val do
      list when is_list(list) and list != [] ->
        if depth + 1 > Wire.max_depth() do
          throw(
            {:omnibuf_encode_error, :max_depth_exceeded,
             "max container depth #{Wire.max_depth()} exceeded"}
          )
        end

        wt = pb_wire_type(fp)
        elems = Enum.map(list, fn e -> encode_pb_element(fp, e, depth + 1) end)

        [
          Wire.encode_tag(fp.fnum, 13),
          Wire.encode_length_prefixed([<<wt>>, Wire.encode_varint(length(list)), elems])
        ]

      _ ->
        []
    end
  end

  defp encode_field(%{embedded?: true} = fp, val, _explicit?, depth) do
    case val do
      nil ->
        []

      sub ->
        if depth + 1 > Wire.max_depth() do
          throw(
            {:omnibuf_encode_error, :max_depth_exceeded,
             "max container depth #{Wire.max_depth()} exceeded"}
          )
        end

        [
          Wire.encode_tag(fp.fnum, 12),
          Wire.encode_length_prefixed(encode_fields(sub, fp.type.__message_props__(), depth + 1))
        ]
    end
  end

  defp encode_field(%{type: :bool} = fp, val, explicit?, _depth) do
    cond do
      val == true -> Wire.encode_tag(fp.fnum, 3)
      val == false and explicit? -> Wire.encode_tag(fp.fnum, 2)
      true -> []
    end
  end

  defp encode_field(fp, val, explicit?, depth) do
    cond do
      is_nil(val) ->
        []

      not explicit? and default_pb_value?(fp, val) ->
        []

      true ->
        wt = pb_wire_type(fp)
        [Wire.encode_tag(fp.fnum, wt), encode_pb_element(fp, val, depth)]
    end
  end

  defp sort_pb_map_entries(entries, key_type) when key_type in [:uint32, :fixed32] do
    Enum.sort_by(entries, fn {k, _v} -> Wire.narrow_uint32(k) end)
  end

  defp sort_pb_map_entries(entries, key_type) when key_type in [:int32, :sint32, :sfixed32] do
    Enum.sort_by(entries, fn {k, _v} -> Wire.narrow_int32(k) end)
  end

  defp sort_pb_map_entries(entries, _key_type) do
    Enum.sort_by(entries, fn {k, _v} -> k end)
  end

  defp default_pb_value?(%{enum?: true, type: {:enum, enum_mod}}, val) do
    enum_to_int(enum_mod, val) == 0
  end

  defp default_pb_value?(%{type: :float}, v) when is_number(v) and v == 0.0 do
    <<v::little-float-32>> == <<0, 0, 0, 0>>
  end

  defp default_pb_value?(%{type: :double}, v) when is_number(v) and v == 0.0 do
    <<v::little-float-64>> == <<0, 0, 0, 0, 0, 0, 0, 0>>
  end

  defp default_pb_value?(%{type: :string}, ""), do: true
  defp default_pb_value?(%{type: :bytes}, <<>>), do: true

  defp default_pb_value?(%{type: t}, 0)
       when t in [
              :uint32,
              :uint64,
              :int32,
              :int64,
              :sint32,
              :sint64,
              :fixed32,
              :fixed64,
              :sfixed32,
              :sfixed64
            ],
       do: true

  defp default_pb_value?(_, _), do: false

  defp encode_pb_element(%{embedded?: true}, nil, depth) do
    if depth + 1 > Wire.max_depth() do
      throw(
        {:omnibuf_encode_error, :max_depth_exceeded,
         "max container depth #{Wire.max_depth()} exceeded"}
      )
    end

    <<0x01>>
  end

  defp encode_pb_element(%{embedded?: true, type: mod}, sub, depth) do
    if depth + 1 > Wire.max_depth() do
      throw(
        {:omnibuf_encode_error, :max_depth_exceeded,
         "max container depth #{Wire.max_depth()} exceeded"}
      )
    end

    Wire.encode_length_prefixed(encode_fields(sub, mod.__message_props__(), depth + 1))
  end

  defp encode_pb_element(%{enum?: true, type: {:enum, enum_mod}}, val, _depth) do
    Wire.encode_varint(Wire.encode_zigzag(Wire.narrow_int32(enum_to_int(enum_mod, val))))
  end

  defp encode_pb_element(%{type: t}, val, depth) when t in [:float, :double] do
    Codec.encode_element(t, normalize_pb_float(t, val), depth)
  end

  defp encode_pb_element(%{type: t}, val, depth), do: Codec.encode_element(t, val, depth)

  defp default_struct(mod) do
    props = mod.__message_props__()
    base = struct(mod)

    Enum.reduce(props.field_props, base, fn {_fnum, fp}, acc ->
      if fp.oneof != nil or fp.repeated? or fp.map? or fp.embedded? do
        acc
      else
        case resolve_pb_decode_default(props.syntax, fp) do
          {:override, val} -> Map.put(acc, fp.name_atom, val)
          :keep -> acc
        end
      end
    end)
  end

  defp resolve_pb_decode_default(_syntax, %{type: t, default: raw})
       when t in [:float, :double] and is_binary(raw) do
    {:override, normalize_pb_float(t, raw)}
  end

  defp resolve_pb_decode_default(_syntax, %{type: :float, default: val}) when is_number(val) do
    {:override, normalize_pb_float(:float, val)}
  end

  defp resolve_pb_decode_default(
         syntax,
         %{enum?: true, default: nil, type: {:enum, enum_mod}} = fp
       ) do
    if explicit_presence_field?(syntax, fp) do
      enum_props = enum_mod.__message_props__()

      if not Map.has_key?(enum_props.field_props, 0) and enum_props.ordered_tags != [] do
        {:override, enum_mod.key(hd(enum_props.ordered_tags))}
      else
        :keep
      end
    else
      :keep
    end
  end

  defp resolve_pb_decode_default(_syntax, _fp), do: :keep

  defp resolve_pb_absent_default(%{default: def_val} = fp) when not is_nil(def_val) do
    normalize_pb_field_value(fp, def_val)
  end

  defp resolve_pb_absent_default(%{embedded?: true}), do: nil
  defp resolve_pb_absent_default(%{repeated?: true}), do: []
  defp resolve_pb_absent_default(%{map?: true}), do: %{}

  defp resolve_pb_absent_default(%{enum?: true, type: {:enum, enum_mod}}) do
    enum_props = enum_mod.__message_props__()

    cond do
      Map.has_key?(enum_props.field_props, 0) -> enum_mod.key(0)
      enum_props.ordered_tags != [] -> enum_mod.key(hd(enum_props.ordered_tags))
      true -> 0
    end
  end

  defp resolve_pb_absent_default(%{type: t}), do: Codec.default_value(t)

  defp normalize_pb_field_value(%{type: t}, val) when t in [:float, :double] do
    normalize_pb_float(t, val)
  end

  defp normalize_pb_field_value(_fp, val), do: val

  defp normalize_pb_float(t, val) when is_binary(val) do
    case Editions.parse_float_default(t, val) do
      {:ok, parsed} -> parsed
      {:error, _} -> raise ArgumentError, "invalid #{t} value: #{inspect(val)}"
    end
  end

  defp normalize_pb_float(:float, val) when is_number(val) do
    case Wire.decode_float32(<<val::little-float-32>>) do
      {:ok, f32, <<>>} -> f32
    end
  end

  defp normalize_pb_float(_t, val), do: val

  defp enum_to_int(_mod, n) when is_integer(n), do: n
  defp enum_to_int(mod, atom) when is_atom(atom), do: mod.value(atom)

  defp pb_wire_type(%{embedded?: true}), do: 12
  defp pb_wire_type(%{enum?: true}), do: 1
  defp pb_wire_type(%{type: t}), do: Codec.wire_type_for(t)

  # ---------------------------------------------------------------------------
  # Decoding
  # ---------------------------------------------------------------------------

  defp decode_into(<<>>, acc, _mod, _depth, budget), do: {:ok, acc, budget}

  defp decode_into(bin, acc, mod, depth, budget) do
    props = mod.__message_props__()
    oneof_names = Map.new(props.oneof, fn {name, idx} -> {idx, name} end)
    decode_loop(bin, acc, %{}, props, oneof_names, depth, budget)
  end

  defp decode_loop(<<>>, acc, array_chunks, _props, _oneof_names, _depth, budget)
       when map_size(array_chunks) == 0,
       do: {:ok, acc, budget}

  defp decode_loop(<<>>, acc, array_chunks, _props, _oneof_names, _depth, budget) do
    acc =
      Enum.reduce(array_chunks, acc, fn {name, rev_chunks}, struct_acc ->
        existing = Map.get(struct_acc, name) || []

        appended =
          case rev_chunks do
            [single] -> single
            many -> many |> Enum.reverse() |> :lists.append()
          end

        merged = if existing == [], do: appended, else: existing ++ appended
        Map.put(struct_acc, name, merged)
      end)

    {:ok, acc, budget}
  end

  defp decode_loop(bin, acc, array_chunks, props, oneof_names, depth, budget) do
    case Wire.decode_tag(bin) do
      {:ok, 0, 12, rest} ->
        case SchemaMeta.decode_field(rest, depth, budget) do
          {:ok, _meta, tail, new_budget} ->
            decode_loop(tail, acc, array_chunks, props, oneof_names, depth, new_budget)

          {:error, _} = err ->
            err
        end

      {:ok, field_num, wt, rest} ->
        case Map.get(props.field_props, field_num) do
          nil ->
            case Wire.skip_validated_with_budget(wt, rest, depth, budget) do
              {:ok, tail, new_budget} ->
                decode_loop(tail, acc, array_chunks, props, oneof_names, depth, new_budget)

              {:error, _} = err ->
                err
            end

          fp ->
            case decode_known_field(fp, wt, rest, acc, array_chunks, oneof_names, depth, budget) do
              {:ok, new_acc, new_chunks, tail, new_budget} ->
                decode_loop(tail, new_acc, new_chunks, props, oneof_names, depth, new_budget)

              {:error, _} = err ->
                err
            end
        end

      {:error, _} = err ->
        err
    end
  end

  defp decode_known_field(
         %{map?: true} = fp,
         14,
         rest,
         acc,
         array_chunks,
         _oneof_names,
         depth,
         %{max_depth: max_depth} = budget
       ) do
    if depth + 1 > max_depth do
      Error.parse(:max_depth_exceeded, "max container depth #{max_depth} exceeded")
    else
      entry_props = fp.type.__message_props__()
      key_fp = Map.fetch!(entry_props.field_props, 1)
      val_fp = Map.fetch!(entry_props.field_props, 2)
      expected_kt = pb_wire_type(key_fp)
      expected_vt = pb_wire_type(val_fp)

      with {:ok, kt, vt, count, entry_bytes, tail} <-
             Wire.decode_map_header(rest, budget.max_elements) do
        if kt != expected_kt or vt != expected_vt do
          Error.parse(
            :collection_type_mismatch,
            "WireMap type mismatch: expected <#{expected_kt}, #{expected_vt}>, got <#{kt}, #{vt}>"
          )
        else
          existing = Map.get(acc, fp.name_atom) || %{}

          with {:ok, budget} <- Wire.add_budget_elements(budget, count),
               {:ok, merged, new_budget} <-
                 decode_pb_map_pairs(
                   key_fp,
                   val_fp,
                   count,
                   entry_bytes,
                   depth + 1,
                   budget,
                   existing
                 ) do
            {:ok, Map.put(acc, fp.name_atom, merged), array_chunks, tail, new_budget}
          end
        end
      end
    end
  end

  defp decode_known_field(
         %{repeated?: true, map?: false} = fp,
         13,
         rest,
         acc,
         array_chunks,
         _oneof_names,
         depth,
         %{max_depth: max_depth} = budget
       ) do
    if depth + 1 > max_depth do
      Error.parse(:max_depth_exceeded, "max container depth #{max_depth} exceeded")
    else
      expected_wt = pb_wire_type(fp)

      with {:ok, actual_wt, count, elem_bytes, tail} <-
             Wire.decode_array_header(rest, budget.max_elements) do
        if actual_wt != expected_wt do
          Error.parse(
            :collection_type_mismatch,
            "WireArray ElementType mismatch: expected #{expected_wt}, got #{actual_wt}"
          )
        else
          with {:ok, budget} <- Wire.add_budget_elements(budget, count),
               {:ok, items, new_budget} <-
                 decode_pb_array_elems(fp, count, elem_bytes, depth + 1, budget, []) do
            array_chunks = Map.update(array_chunks, fp.name_atom, [items], &[items | &1])
            {:ok, acc, array_chunks, tail, new_budget}
          end
        end
      end
    end
  end

  defp decode_known_field(
         %{embedded?: true, repeated?: false, map?: false} = fp,
         12,
         rest,
         acc,
         array_chunks,
         oneof_names,
         depth,
         %{max_depth: max_depth} = budget
       ) do
    if depth + 1 > max_depth do
      Error.parse(:max_depth_exceeded, "max container depth #{max_depth} exceeded")
    else
      existing =
        case fp.oneof do
          nil ->
            Map.get(acc, fp.name_atom)

          idx ->
            oneof_key = Map.fetch!(oneof_names, idx)

            case Map.get(acc, oneof_key) do
              {fname, sub} when fname == fp.name_atom -> sub
              _ -> nil
            end
        end

      with {:ok, body, tail} <- Wire.decode_length_prefixed(rest),
           {:ok, sub, new_budget} <-
             decode_into(body, existing || default_struct(fp.type), fp.type, depth + 1, budget) do
        {:ok, put_pb_field(acc, fp, sub, oneof_names), array_chunks, tail, new_budget}
      end
    end
  end

  defp decode_known_field(
         %{type: :bool, repeated?: false} = fp,
         wt,
         rest,
         acc,
         array_chunks,
         oneof_names,
         _depth,
         budget
       )
       when wt in [2, 3] do
    {:ok, put_pb_field(acc, fp, wt == 3, oneof_names), array_chunks, rest, budget}
  end

  defp decode_known_field(
         %{repeated?: false, embedded?: false, map?: false} = fp,
         wt,
         rest,
         acc,
         array_chunks,
         oneof_names,
         depth,
         budget
       ) do
    expected_wt = pb_wire_type(fp)

    if wt == expected_wt do
      case decode_pb_element(fp, rest, depth, budget) do
        {:ok, val, tail, new_budget} ->
          {:ok, put_pb_field(acc, fp, val, oneof_names), array_chunks, tail, new_budget}

        {:error, _} = err ->
          err
      end
    else
      case Wire.skip_validated_with_budget(wt, rest, depth, budget) do
        {:ok, tail, new_budget} -> {:ok, acc, array_chunks, tail, new_budget}
        {:error, _} = err -> err
      end
    end
  end

  defp decode_known_field(_fp, wt, rest, acc, array_chunks, _oneof_names, depth, budget) do
    case Wire.skip_validated_with_budget(wt, rest, depth, budget) do
      {:ok, tail, new_budget} -> {:ok, acc, array_chunks, tail, new_budget}
      {:error, _} = err -> err
    end
  end

  defp put_pb_field(acc, %{oneof: nil, name_atom: name}, val, _oneof_names) do
    Map.put(acc, name, val)
  end

  defp put_pb_field(acc, %{oneof: idx, name_atom: name}, val, oneof_names) do
    oneof_key = Map.fetch!(oneof_names, idx)
    Map.put(acc, oneof_key, {name, val})
  end

  defp decode_pb_array_elems(_fp, 0, <<>>, _depth, budget, acc),
    do: {:ok, Enum.reverse(acc), budget}

  defp decode_pb_array_elems(_fp, 0, _trailing, _depth, _budget, _acc),
    do: Error.parse(:trailing_bytes, "trailing bytes in WireArray")

  defp decode_pb_array_elems(fp, count, bin, depth, budget, acc) do
    case decode_pb_element(fp, bin, depth, budget) do
      {:ok, val, rest, new_budget} ->
        decode_pb_array_elems(fp, count - 1, rest, depth, new_budget, [val | acc])

      {:error, _} = err ->
        err
    end
  end

  defp decode_pb_map_pairs(_kfp, _vfp, 0, <<>>, _depth, budget, acc), do: {:ok, acc, budget}

  defp decode_pb_map_pairs(_kfp, _vfp, 0, _trailing, _depth, _budget, _acc),
    do: Error.parse(:trailing_bytes, "trailing bytes in WireMap")

  defp decode_pb_map_pairs(key_fp, val_fp, count, bin, depth, budget, acc) do
    with {:ok, k, after_k, budget} <- decode_pb_element(key_fp, bin, depth, budget),
         {:ok, v, after_v, budget} <- decode_pb_element(val_fp, after_k, depth, budget) do
      decode_pb_map_pairs(key_fp, val_fp, count - 1, after_v, depth, budget, Map.put(acc, k, v))
    end
  end

  defp decode_pb_element(
         %{embedded?: true, type: mod},
         bin,
         depth,
         %{max_depth: max_depth} = budget
       ) do
    if depth + 1 > max_depth do
      Error.parse(:max_depth_exceeded, "max container depth #{max_depth} exceeded")
    else
      with {:ok, body, tail} <- Wire.decode_length_prefixed(bin),
           {:ok, sub, new_budget} <-
             decode_into(body, default_struct(mod), mod, depth + 1, budget) do
        {:ok, sub, tail, new_budget}
      end
    end
  end

  defp decode_pb_element(%{enum?: true, type: {:enum, enum_mod}}, bin, _depth, budget) do
    with {:ok, u, tail} <- Wire.decode_varint(bin) do
      int_val = Wire.narrow_int32(Wire.decode_zigzag(u))

      val =
        try do
          enum_mod.key(int_val)
        rescue
          FunctionClauseError -> int_val
        end

      {:ok, val, tail, budget}
    end
  end

  defp decode_pb_element(%{type: t}, bin, depth, budget) do
    Codec.decode_element(t, bin, depth, budget)
  end
end
