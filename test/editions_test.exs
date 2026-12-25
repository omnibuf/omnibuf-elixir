defmodule OmniBuf.EditionsTest do
  use ExUnit.Case, async: false

  alias Google.Protobuf.Compiler.{CodeGeneratorRequest, CodeGeneratorResponse}

  alias Google.Protobuf.{
    DescriptorProto,
    FeatureSet,
    FieldDescriptorProto,
    FileDescriptorProto,
    FileDescriptorSet,
    FileOptions,
    MessageOptions,
    OneofDescriptorProto,
    OneofOptions
  }

  alias OmniBuf.{Blind, Native, Wire}
  alias OmniBuf.Plugin.Generator
  alias OmniBuf.Protobuf, as: OmniProtobuf

  @escript_path Path.expand("../protoc-gen-omnibuf-elixir", __DIR__)

  setup do
    prev = Native.enabled?()

    on_exit(fn ->
      _ = Native.set_enabled(prev)
    end)

    :ok
  end

  defp modes do
    if Native.loaded?(), do: [false, true], else: [false]
  end

  defp mod!(parts) when is_list(parts), do: Module.concat(parts)

  defp tmp_dir! do
    dir = Path.join(System.tmp_dir!(), "omnibuf_editions_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp compile_proto_to_fds!(files_map) do
    dir = tmp_dir!()
    fds_path = Path.join(dir, "descriptors.pb")

    paths =
      Enum.map(files_map, fn {rel, content} ->
        full = Path.join(dir, rel)
        File.mkdir_p!(Path.dirname(full))
        File.write!(full, content)
        full
      end)

    {out, status} =
      System.cmd(
        "protoc",
        ["-I", dir, "--include_imports", "--descriptor_set_out=#{fds_path}" | paths],
        stderr_to_stdout: true
      )

    assert status == 0, "protoc failed (status #{status}):\n#{out}"
    FileDescriptorSet.decode(File.read!(fds_path)).file
  end

  defp generate_and_compile!(files_map, target_names, module_prefix) do
    proto_files = compile_proto_to_fds!(files_map)

    req = %CodeGeneratorRequest{
      file_to_generate: target_names,
      parameter: "module_prefix=#{module_prefix}",
      proto_file: proto_files
    }

    resp = Generator.generate(req)
    assert resp.error == nil, "unexpected generator error: #{inspect(resp.error)}"
    assert resp.supported_features == 3
    assert resp.minimum_edition == 1000
    assert resp.maximum_edition == 1002

    Enum.each(resp.file, fn f ->
      Code.compile_string(f.content, f.name)
    end)

    resp
  end

  defp run_protoc_plugin!(files_map, target_names, module_prefix) do
    assert File.exists?(@escript_path),
           "plugin escript not found at #{@escript_path}; run `mix escript.build`"

    dir = tmp_dir!()
    out_dir = Path.join(dir, "out")
    File.mkdir_p!(out_dir)

    Enum.each(files_map, fn {rel, content} ->
      full = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, content)
    end)

    target_paths = Enum.map(target_names, &Path.join(dir, &1))

    {output, status} =
      System.cmd(
        "protoc",
        [
          "-I",
          dir,
          "--plugin=protoc-gen-omnibuf-elixir=#{@escript_path}",
          "--omnibuf-elixir_out=#{out_dir}",
          "--omnibuf-elixir_opt=module_prefix=#{module_prefix}"
          | target_paths
        ],
        stderr_to_stdout: true
      )

    generated =
      out_dir
      |> Path.join("**/*_omnibuf.ex")
      |> Path.wildcard()
      |> Enum.into(%{}, fn path ->
        {Path.relative_to(path, out_dir), File.read!(path)}
      end)

    {status, output, generated}
  end

  describe "real protoc 36.2 + escript E2E across Editions 2023, 2024, and 2026" do
    test "generates, compiles, and round-trips Edition 2023, 2024, and 2026 via protoc-gen-omnibuf-elixir escript" do
      e2023 = """
      edition = "2023";
      package e23;

      enum Status {
        STATUS_UNSPECIFIED = 0;
        STATUS_ACTIVE = 1;
      }

      message Item {
        int32 id = 1;
        string label = 2;
        bool flag = 3;
        Status status = 4;
      }
      """

      e2024 = """
      edition = "2024";
      package e24;

      option features.default_symbol_visibility = STRICT;
      option features.enforce_naming_style = STYLE2024;

      export enum Kind {
        KIND_UNSPECIFIED = 0;
        KIND_ALPHA = 1;
      }

      local message LocalHelper {
        int32 code = 1;
      }

      export message Record {
        int32 count = 1;
        Kind kind = 2;
        LocalHelper helper = 3;
        LocalHelper delimited_helper = 4 [features.message_encoding = DELIMITED];
      }
      """

      e2026 = """
      edition = "2026";
      package e26;

      option features.enforce_naming_style = STYLE2024;

      export message Envelope {
        option features.enforce_proto_limits = PROTO_LIMITS2026;
        uint64 seq = 1;
        bool ok = 2;
        string payload = 3;
        oneof body {
          int32 code = 4;
          string note = 5;
        }
      }
      """

      files = %{
        "e2023.proto" => e2023,
        "e2024.proto" => e2024,
        "e2026.proto" => e2026
      }

      # Confirm protoc 36.2 emits raw integer 1002 for Edition 2026 in elixir-protobuf
      fds = compile_proto_to_fds!(files)
      f26 = Enum.find(fds, &(&1.name == "e2026.proto"))
      assert f26.syntax == "editions"
      assert f26.edition == 1002

      prefix = "OmniBuf.EditionsTest.Escript"

      # Execute real protoc invoking the compiled escript plugin
      {status, output, generated} =
        run_protoc_plugin!(files, ["e2023.proto", "e2024.proto", "e2026.proto"], prefix)

      assert status == 0, "protoc plugin execution failed:\n#{output}"
      assert Map.has_key?(generated, "e2023_omnibuf.ex")
      assert Map.has_key?(generated, "e2024_omnibuf.ex")
      assert Map.has_key?(generated, "e2026_omnibuf.ex")

      for {name, code} <- generated do
        Code.compile_string(code, name)
      end

      item_mod = mod!([prefix, "E23", "Item"])
      record_mod = mod!([prefix, "E24", "Record"])
      helper_mod = mod!([prefix, "E24", "LocalHelper"])
      env_mod = mod!([prefix, "E26", "Envelope"])

      for native? <- modes() do
        :ok = Native.set_enabled(native?)

        # Edition 2023 explicit presence: zero/false/empty differ from absent
        empty_item = struct(item_mod)
        assert item_mod.encode(empty_item) == <<>>
        assert {:ok, ^empty_item} = item_mod.decode(<<>>)

        zero_item = struct(item_mod, id: 0, label: "", flag: false, status: 0)
        z_bin = item_mod.encode(zero_item)
        assert byte_size(z_bin) > 0
        assert {:ok, ^zero_item} = item_mod.decode(z_bin)

        # Edition 2024 with export/local and DELIMITED submessage
        rec =
          struct(record_mod,
            count: 0,
            kind: 99,
            helper: struct(helper_mod, code: 0),
            delimited_helper: struct(helper_mod, code: 7)
          )

        rec_bin = record_mod.encode(rec)
        assert {:ok, ^rec} = record_mod.decode(rec_bin)

        # Edition 2026 with explicit bool false + active zero oneof
        env = struct(env_mod, seq: 0, ok: false, payload: "", body: {:code, 0})
        env_bin = env_mod.encode(env)
        assert byte_size(env_bin) > 0
        assert {:ok, ^env} = env_mod.decode(env_bin)
      end
    end

    test "CodeGeneratorResponse encodes and decodes minimum_edition=1000 and maximum_edition=1002" do
      resp = %CodeGeneratorResponse{
        supported_features: 3,
        minimum_edition: 1000,
        maximum_edition: 1002
      }

      bin = CodeGeneratorResponse.encode(resp)
      decoded = CodeGeneratorResponse.decode(bin)
      assert decoded.supported_features == 3
      assert decoded.minimum_edition == 1000
      assert decoded.maximum_edition == 1002
    end
  end

  describe "explicit presence, inherited overrides, collections, delimited messages, and oneofs" do
    test "distinguishes absent nil from explicit zero/false/empty across all scalar types in Elixir and NIF modes" do
      proto = """
      edition = "2023";
      package pres;

      enum Color {
        COLOR_UNSPECIFIED = 0;
        COLOR_RED = 1;
      }

      message Child {
        int32 v = 1;
      }

      message AllExplicit {
        int32 f_i32 = 1;
        int64 f_i64 = 2;
        uint32 f_u32 = 3;
        uint64 f_u64 = 4;
        sint32 f_s32 = 5;
        sint64 f_s64 = 6;
        fixed32 f_fx32 = 7;
        fixed64 f_fx64 = 8;
        sfixed32 f_sfx32 = 9;
        sfixed64 f_sfx64 = 10;
        float f_f32 = 11;
        double f_f64 = 12;
        bool f_bool = 13;
        string f_str = 14;
        bytes f_bytes = 15;
        Color f_enum = 16;
        Child f_child = 17;
      }
      """

      prefix = "OmniBuf.EditionsTest.Pres"
      generate_and_compile!(%{"pres.proto" => proto}, ["pres.proto"], prefix)
      mod = mod!([prefix, "Pres", "AllExplicit"])
      child_mod = mod!([prefix, "Pres", "Child"])

      absent = struct(mod)

      for field <- [
            :f_i32,
            :f_i64,
            :f_u32,
            :f_u64,
            :f_s32,
            :f_s64,
            :f_fx32,
            :f_fx64,
            :f_sfx32,
            :f_sfx64,
            :f_f32,
            :f_f64,
            :f_bool,
            :f_str,
            :f_bytes,
            :f_enum,
            :f_child
          ] do
        assert Map.fetch!(absent, field) == nil
      end

      explicit_zeros =
        struct(mod,
          f_i32: 0,
          f_i64: 0,
          f_u32: 0,
          f_u64: 0,
          f_s32: 0,
          f_s64: 0,
          f_fx32: 0,
          f_fx64: 0,
          f_sfx32: 0,
          f_sfx64: 0,
          f_f32: 0.0,
          f_f64: 0.0,
          f_bool: false,
          f_str: "",
          f_bytes: <<>>,
          f_enum: 0,
          f_child: struct(child_mod)
        )

      # Verify WireBoolFalse (tag 2) for explicit false and WireBoolTrue (tag 3) for true
      only_false_bin = mod.encode(struct(mod, f_bool: false))
      assert only_false_bin == Wire.encode_tag(13, Wire.wire_bool_false())

      only_true_bin = mod.encode(struct(mod, f_bool: true))
      assert only_true_bin == Wire.encode_tag(13, Wire.wire_bool_true())

      bins =
        for native? <- modes() do
          :ok = Native.set_enabled(native?)
          assert mod.encode(absent) == <<>>
          assert {:ok, ^absent} = mod.decode(<<>>)

          bin = mod.encode(explicit_zeros)
          assert byte_size(bin) > 0
          assert {:ok, ^explicit_zeros} = mod.decode(bin)

          # Merge semantics: absent wire keeps existing; present zero overwrites non-zero
          non_zero = struct(mod, f_i32: 42, f_bool: true, f_str: "abc")
          assert {:ok, ^non_zero} = mod.merge(non_zero, <<>>)

          zero_patch = mod.encode(struct(mod, f_i32: 0, f_bool: false, f_str: ""))
          assert {:ok, merged} = mod.merge(non_zero, zero_patch)
          assert merged.f_i32 == 0
          assert merged.f_bool == false
          assert merged.f_str == ""

          bin
        end

      if length(bins) == 2 do
        assert Enum.at(bins, 0) == Enum.at(bins, 1)
      end
    end

    test "resolves inherited feature overrides across file -> message -> nested -> field" do
      implicit_file = """
      edition = "2023";
      package inherit_impl;

      option features.field_presence = IMPLICIT;
      option features.json_format = LEGACY_BEST_EFFORT;

      message MsgImplicit {
        int32 impl_a = 1;
        int32 expl_b = 2 [features.field_presence = EXPLICIT];

        message Nested {
          bool impl_nested = 1;
          bool expl_nested = 2 [features.field_presence = EXPLICIT];
        }

        Nested nested = 3 [features.message_encoding = DELIMITED];
      }

      message ExplicitChild {
        int32 expl_c = 1 [features.field_presence = EXPLICIT];
        string impl_d = 2;
      }

      message ImplicitParentWithExplicitChild {
        int32 tag = 1;
        ExplicitChild child = 2;
      }
      """

      explicit_file = """
      edition = "2023";
      package inherit_expl;

      message MsgExplicit {
        int32 expl_c = 1;
        string impl_d = 2 [features.field_presence = IMPLICIT];
      }
      """

      prefix = "OmniBuf.EditionsTest.Inherit"

      generate_and_compile!(
        %{"inherit_impl.proto" => implicit_file, "inherit_expl.proto" => explicit_file},
        ["inherit_impl.proto", "inherit_expl.proto"],
        prefix
      )

      m_impl = mod!([prefix, "InheritImpl", "MsgImplicit"])
      m_nested = mod!([prefix, "InheritImpl", "MsgImplicit", "Nested"])
      m_child = mod!([prefix, "InheritImpl", "ExplicitChild"])
      m_parent = mod!([prefix, "InheritImpl", "ImplicitParentWithExplicitChild"])
      m_expl = mod!([prefix, "InheritExpl", "MsgExplicit"])

      assert struct(m_impl).impl_a == 0
      assert struct(m_impl).expl_b == nil
      assert struct(m_nested).impl_nested == false
      assert struct(m_nested).expl_nested == nil
      assert struct(m_expl).expl_c == nil
      assert struct(m_expl).impl_d == ""

      for native? <- modes() do
        :ok = Native.set_enabled(native?)

        # Implicit zero omitted; explicit zero encoded
        assert m_impl.encode(struct(m_impl, impl_a: 0, expl_b: nil)) == <<>>
        b = m_impl.encode(struct(m_impl, impl_a: 0, expl_b: 0))
        assert byte_size(b) > 0
        assert {:ok, dec} = m_impl.decode(b)
        assert dec.impl_a == 0
        assert dec.expl_b == 0

        # Explicit default file with field-level IMPLICIT override
        assert m_expl.encode(struct(m_expl, expl_c: nil, impl_d: "")) == <<>>
        eb = m_expl.encode(struct(m_expl, expl_c: 0, impl_d: ""))
        assert byte_size(eb) > 0
        assert {:ok, edec} = m_expl.decode(eb)
        assert edec.expl_c == 0
        assert edec.impl_d == ""

        # Nested explicit child inside implicit parent (verifies NIF fallback walks schema graph)
        p =
          struct(m_parent,
            tag: 0,
            child: struct(m_child, expl_c: 0, impl_d: "")
          )

        p_bin = m_parent.encode(p)
        assert {:ok, p_dec} = m_parent.decode(p_bin)
        assert p_dec.tag == 0
        assert p_dec.child.expl_c == 0
        assert p_dec.child.impl_d == ""
      end

      # Verify descriptor-level MessageOptions -> Nested -> Field feature inheritance
      desc_prefix = "OmniBuf.EditionsTest.MsgInherit"

      req = %CodeGeneratorRequest{
        file_to_generate: ["msg_inherit.proto"],
        parameter: "module_prefix=#{desc_prefix}",
        proto_file: [
          %FileDescriptorProto{
            name: "msg_inherit.proto",
            package: "mi",
            syntax: "editions",
            edition: :EDITION_2023,
            options: %FileOptions{features: %FeatureSet{field_presence: :IMPLICIT}},
            message_type: [
              %DescriptorProto{
                name: "Outer",
                options: %MessageOptions{features: %FeatureSet{field_presence: :EXPLICIT}},
                field: [
                  %FieldDescriptorProto{
                    name: "outer_expl",
                    number: 1,
                    label: :LABEL_OPTIONAL,
                    type: :TYPE_INT32
                  }
                ],
                nested_type: [
                  %DescriptorProto{
                    name: "Inner",
                    field: [
                      %FieldDescriptorProto{
                        name: "inner_expl",
                        number: 1,
                        label: :LABEL_OPTIONAL,
                        type: :TYPE_BOOL
                      },
                      %FieldDescriptorProto{
                        name: "inner_impl",
                        number: 2,
                        label: :LABEL_OPTIONAL,
                        type: :TYPE_BOOL,
                        options: %Google.Protobuf.FieldOptions{
                          features: %FeatureSet{field_presence: :IMPLICIT}
                        }
                      }
                    ]
                  }
                ]
              }
            ]
          }
        ]
      }

      resp = Generator.generate(req)
      assert resp.error == nil
      Enum.each(resp.file, &Code.compile_string(&1.content, &1.name))

      outer_mod = mod!([desc_prefix, "Mi", "Outer"])
      inner_mod = mod!([desc_prefix, "Mi", "Outer", "Inner"])
      assert struct(outer_mod).outer_expl == nil
      assert struct(inner_mod).inner_expl == nil
      assert struct(inner_mod).inner_impl == false
    end

    test "supports open enums, packed/expanded repeated, maps, delimited messages, and zero defaults" do
      proto = """
      edition = "2023";
      package feat;

      option features.json_format = ALLOW;

      enum OpenStatus {
        OPEN_STATUS_UNSPECIFIED = 0;
        OPEN_STATUS_OK = 1;
      }

      message Child {
        int32 x = 1;
        string name = 2;
      }

      message FeatureMix {
        OpenStatus status = 1 [default = OPEN_STATUS_UNSPECIFIED];
        int32 zero_i = 2 [default = 0];
        bool zero_b = 3 [default = false];
        string zero_s = 4 [default = ""];
        bytes zero_by = 5 [default = ""];
        float zero_f = 6 [default = 0.0];
        double zero_d = 7 [default = 0];
        repeated int32 packed_nums = 8 [features.repeated_field_encoding = PACKED];
        repeated int32 expanded_nums = 9 [features.repeated_field_encoding = EXPANDED];
        repeated Child children = 10;
        Child delim_one = 11 [features.message_encoding = DELIMITED];
        repeated Child delim_many = 12 [features.message_encoding = DELIMITED];
        map<string, int32> scores = 13;
        map<string, Child> child_map = 14;
      }
      """

      prefix = "OmniBuf.EditionsTest.Feat"
      generate_and_compile!(%{"feat.proto" => proto}, ["feat.proto"], prefix)
      mod = mod!([prefix, "Feat", "FeatureMix"])
      child_mod = mod!([prefix, "Feat", "Child"])

      for native? <- modes() do
        :ok = Native.set_enabled(native?)

        # Unknown positive and negative open enum values preserved
        msg =
          struct(mod,
            status: 1234,
            packed_nums: [1, 2, 3],
            expanded_nums: [-5, 0, 5],
            children: [struct(child_mod, x: 1, name: "a")],
            delim_one: struct(child_mod, x: 0, name: ""),
            delim_many: [struct(child_mod, x: 2, name: "b"), struct(child_mod, x: 3, name: "c")],
            scores: %{"a" => 10, "b" => 0},
            child_map: %{"k" => struct(child_mod, x: 9, name: "v")}
          )

        bin = mod.encode(msg)
        assert {:ok, ^msg} = mod.decode(bin)

        neg_enum = struct(mod, status: -7)
        assert {:ok, ^neg_enum} = mod.decode(mod.encode(neg_enum))
      end
    end

    test "supports Editions synthetic TYPE_GROUP descriptor as normal WireSubMsg" do
      prefix = "OmniBuf.EditionsTest.Group"

      req = %CodeGeneratorRequest{
        file_to_generate: ["delim_group.proto"],
        parameter: "module_prefix=#{prefix}",
        proto_file: [
          %FileDescriptorProto{
            name: "delim_group.proto",
            package: "dg",
            syntax: "editions",
            edition: :EDITION_2023,
            message_type: [
              %DescriptorProto{
                name: "Sub",
                field: [
                  %FieldDescriptorProto{
                    name: "v",
                    number: 1,
                    label: :LABEL_OPTIONAL,
                    type: :TYPE_INT32
                  }
                ]
              },
              %DescriptorProto{
                name: "Holder",
                field: [
                  %FieldDescriptorProto{
                    name: "g",
                    number: 1,
                    label: :LABEL_OPTIONAL,
                    type: :TYPE_GROUP,
                    type_name: ".dg.Sub"
                  },
                  %FieldDescriptorProto{
                    name: "gs",
                    number: 2,
                    label: :LABEL_REPEATED,
                    type: :TYPE_GROUP,
                    type_name: ".dg.Sub"
                  }
                ]
              }
            ]
          }
        ]
      }

      resp = Generator.generate(req)
      assert resp.error == nil
      Enum.each(resp.file, &Code.compile_string(&1.content, &1.name))

      holder = mod!([prefix, "Dg", "Holder"])
      sub = mod!([prefix, "Dg", "Sub"])

      msg = struct(holder, g: struct(sub, v: 0), gs: [struct(sub, v: 1), struct(sub, v: 2)])
      assert {:ok, ^msg} = holder.decode(holder.encode(msg))
    end

    test "supports oneof in eager structs, Opaque views, and self-describing Blind decode" do
      proto = """
      edition = "2024";
      package oo;

      export message Payload {
        int32 a = 1;
        string b = 2;
      }

      export message Event {
        uint32 id = 1;
        oneof choice {
          int32 opt_int = 2;
          string opt_str = 3;
          bool opt_bool = 4;
          bytes opt_bytes = 5;
          Payload opt_sub = 6;
        }
      }
      """

      prefix = "OmniBuf.EditionsTest.OO"
      generate_and_compile!(%{"oo.proto" => proto}, ["oo.proto"], prefix)
      mod = mod!([prefix, "Oo", "Event"])
      op_mod = mod!([prefix, "Oo", "Event", "Opaque"])
      sub_mod = mod!([prefix, "Oo", "Payload"])

      for native? <- modes() do
        :ok = Native.set_enabled(native?)

        # Absent oneof
        empty = struct(mod)
        assert empty.choice == nil
        assert mod.encode(empty) == <<>>
        assert {:ok, ^empty} = mod.decode(<<>>)
        assert op_mod.get_choice(op_mod.new(<<>>)) == nil

        # Active zero/false/empty/submsg branches
        for branch <- [
              {:opt_int, 0},
              {:opt_str, ""},
              {:opt_bool, false},
              {:opt_bool, true},
              {:opt_bytes, <<>>},
              {:opt_sub, struct(sub_mod)},
              {:opt_sub, struct(sub_mod, a: 7, b: "ok")}
            ] do
          msg = struct(mod, id: 1, choice: branch)
          bin = mod.encode(msg)
          assert byte_size(bin) > 0
          assert {:ok, ^msg} = mod.decode(bin)
          assert op_mod.get_choice(op_mod.new(bin)) == branch
        end

        # Switching branch on wire: last branch wins
        p1 = mod.encode(struct(mod, choice: {:opt_int, 99}))
        p2 = mod.encode(struct(mod, choice: {:opt_str, ""}))
        combined = p1 <> p2
        assert {:ok, dec} = mod.decode(combined)
        assert dec.choice == {:opt_str, ""}
        assert op_mod.get_choice(op_mod.new(combined)) == {:opt_str, ""}

        # Consecutive submsg branch merges; sibling in between resets
        s1 = mod.encode(struct(mod, choice: {:opt_sub, struct(sub_mod, a: 1)}))
        s2 = mod.encode(struct(mod, choice: {:opt_sub, struct(sub_mod, b: "two")}))

        merged_sub = struct(sub_mod, a: 1, b: "two")
        assert {:ok, dec_consec} = mod.decode(s1 <> s2)
        assert dec_consec.choice == {:opt_sub, merged_sub}
        assert op_mod.get_choice(op_mod.new(s1 <> s2)) == {:opt_sub, merged_sub}

        interleaved = s1 <> p1 <> s2
        reset_sub = struct(sub_mod, a: nil, b: "two")
        assert {:ok, dec_reset} = mod.decode(interleaved)
        assert dec_reset.choice == {:opt_sub, reset_sub}
        assert op_mod.get_choice(op_mod.new(interleaved)) == {:opt_sub, reset_sub}

        # Opaque mutation: switch branch and strip old sibling wire bytes
        op =
          s1
          |> op_mod.new()
          |> op_mod.set_choice({:opt_bool, false})

        assert op_mod.get_choice(op) == {:opt_bool, false}
        spliced = op_mod.marshal!(op)
        assert {:ok, dec_spliced} = mod.decode(spliced)
        assert dec_spliced.choice == {:opt_bool, false}
        # Confirm field 6 (opt_sub) was removed, leaving only field 4 WireBoolFalse
        assert spliced == Wire.encode_tag(4, Wire.wire_bool_false())

        # Opaque clear via nil and {branch, nil}
        cleared = spliced |> op_mod.new() |> op_mod.set_choice(nil) |> op_mod.marshal!()
        assert cleared == <<>>

        cleared2 =
          spliced |> op_mod.new() |> op_mod.set_choice({:opt_bool, nil}) |> op_mod.marshal!()

        assert cleared2 == <<>>

        # Self-describing Blind decode resolves oneof branch and child names
        sd =
          mod.encode(struct(mod, id: 5, choice: {:opt_sub, struct(sub_mod, a: 10, b: "hi")}),
            self_describing: true
          )

        assert {:ok, blind} = Blind.decode(sd)
        assert blind["id"] == 5
        assert blind["opt_sub"] == %{"a" => 10, "b" => "hi"}
      end
    end

    test "Opaque views read absent nil vs present zero and splice optional fields cleanly" do
      proto = """
      edition = "2023";
      package opq;

      message Metrics {
        int32 count = 1;
        bool ok = 2;
        string note = 3;
        bytes raw = 4;
        float ratio = 5;
      }
      """

      prefix = "OmniBuf.EditionsTest.Opq"
      generate_and_compile!(%{"opq.proto" => proto}, ["opq.proto"], prefix)
      mod = mod!([prefix, "Opq", "Metrics"])
      op_mod = mod!([prefix, "Opq", "Metrics", "Opaque"])

      for native? <- modes() do
        :ok = Native.set_enabled(native?)

        # Absent fields return nil
        empty_op = op_mod.new(<<>>)
        assert op_mod.get_count(empty_op) == nil
        assert op_mod.has_count?(empty_op) == false
        assert op_mod.get_ok(empty_op) == nil
        assert op_mod.has_ok?(empty_op) == false
        assert op_mod.get_note(empty_op) == nil
        assert op_mod.get_raw(empty_op) == nil
        assert op_mod.get_ratio(empty_op) == nil

        # Set explicit zero/false/empty via Opaque setters
        spliced =
          empty_op
          |> op_mod.set_count(0)
          |> op_mod.set_ok(false)
          |> op_mod.set_note("")
          |> op_mod.set_raw(<<>>)
          |> op_mod.set_ratio(0.0)
          |> op_mod.marshal!()

        assert byte_size(spliced) > 0

        # Read back from wire via fresh Opaque view
        read_op = op_mod.new(spliced)
        assert op_mod.get_count(read_op) == 0
        assert op_mod.has_count?(read_op) == true
        assert op_mod.get_ok(read_op) == false
        assert op_mod.has_ok?(read_op) == true
        assert op_mod.get_note(read_op) == ""
        assert op_mod.get_raw(read_op) == <<>>
        assert op_mod.get_ratio(read_op) == 0.0

        # Decode with struct codec matches
        assert {:ok, dec} = mod.decode(spliced)
        assert dec.count == 0
        assert dec.ok == false
        assert dec.note == ""
        assert dec.raw == <<>>
        assert dec.ratio == 0.0

        # Clear specific fields to nil and verify removal
        cleared =
          read_op
          |> op_mod.set_count(nil)
          |> op_mod.set_ok(nil)
          |> op_mod.set_note(nil)
          |> op_mod.set_raw(nil)
          |> op_mod.set_ratio(nil)
          |> op_mod.marshal!()

        assert cleared == <<>>
        assert {:ok, empty_dec} = mod.decode(cleared)
        assert empty_dec == struct(mod)
      end
    end
  end

  describe "OmniBuf.Protobuf reflection codec explicit presence and open enums" do
    defmodule RefEnum do
      use Protobuf, enum: true, syntax: :proto3
      field(:ZERO, 0)
      field(:ONE, 1)
    end

    defmodule RefProto3Optional do
      use Protobuf, syntax: :proto3

      field(:impl_int, 1, type: :int32)
      field(:opt_int, 2, proto3_optional: true, type: :int32)
      field(:opt_bool, 3, proto3_optional: true, type: :bool)
      field(:opt_str, 4, proto3_optional: true, type: :string)
      field(:opt_bytes, 5, proto3_optional: true, type: :bytes)
      field(:opt_float, 6, proto3_optional: true, type: :float)
      field(:opt_enum, 7, proto3_optional: true, type: RefEnum, enum: true)
    end

    defmodule RefEditions do
      use Protobuf, syntax: :editions

      field(:count, 1, optional: true, type: :int32)
      field(:flag, 2, optional: true, type: :bool)
      field(:label, 3, optional: true, type: :string)
      field(:status, 4, optional: true, type: RefEnum, enum: true)
    end

    test "encodes explicit zero/false/empty for proto3_optional and editions optional fields" do
      # Absent optional fields produce empty bytes
      assert OmniProtobuf.encode(%RefProto3Optional{}) == <<>>

      # Present explicit zeros/false/empty encode on wire and round-trip
      p3 = %RefProto3Optional{
        impl_int: 0,
        opt_int: 0,
        opt_bool: false,
        opt_str: "",
        opt_bytes: <<>>,
        opt_float: 0.0,
        opt_enum: :ZERO
      }

      p3_bin = OmniProtobuf.encode(p3)
      assert byte_size(p3_bin) > 0
      assert {:ok, ^p3} = OmniProtobuf.decode(p3_bin, RefProto3Optional)

      # Explicit false encodes WireBoolFalse tag 2
      assert OmniProtobuf.encode(%RefProto3Optional{opt_bool: false}) ==
               Wire.encode_tag(3, Wire.wire_bool_false())

      # Editions syntax with optional: true fields and unknown negative enum value
      assert OmniProtobuf.encode(%RefEditions{}) == <<>>

      ed = %RefEditions{count: 0, flag: false, label: "", status: :ZERO}
      ed_bin = OmniProtobuf.encode(ed)
      assert byte_size(ed_bin) > 0
      assert {:ok, ^ed} = OmniProtobuf.decode(ed_bin, RefEditions)

      # Unknown positive and negative open enum values round-trip safely
      ed_unk = %RefEditions{status: -42}
      assert {:ok, ^ed_unk} = OmniProtobuf.decode(OmniProtobuf.encode(ed_unk), RefEditions)
    end

    defmodule RefClosedColor do
      use Protobuf, enum: true, syntax: :editions
      field(:CLOSED_COLOR_RED, 1)
      field(:CLOSED_COLOR_BLUE, 2)
    end

    defmodule RefClosedNegFirst do
      use Protobuf, enum: true, syntax: :editions
      field(:CLOSED_NEG_FIRST, -3)
      field(:CLOSED_NEG_SECOND, 5)
    end

    defmodule RefClosedMapTag do
      use Protobuf, enum: true, syntax: :editions
      field(:CLOSED_MAP_TAG_UNSPECIFIED, 0)
      field(:CLOSED_MAP_TAG_PRIMARY, 1)
    end

    defmodule RefOpenMode do
      use Protobuf, enum: true, syntax: :editions
      field(:OPEN_MODE_UNSPECIFIED, 0)
      field(:OPEN_MODE_FAST, 7)
    end

    defmodule RefNestedDefaults do
      use Protobuf, syntax: :editions
      field(:port, 1, optional: true, type: :uint32, default: 8080)
      field(:color, 2, optional: true, type: RefClosedColor, enum: true)
    end

    defmodule RefConfig.LabelsEntry do
      use Protobuf, map: true, syntax: :editions
      field(:key, 1, type: :string)
      field(:value, 2, type: RefClosedMapTag, enum: true)
    end

    defmodule RefConfig do
      use Protobuf, syntax: :editions

      field(:timeout_ms, 1, optional: true, type: :int32, default: 5000)
      field(:offset, 2, optional: true, type: :int64, default: -42)
      field(:retries, 3, optional: true, type: :uint32, default: 3)
      field(:enabled, 4, optional: true, type: :bool, default: true)
      field(:neg_zero_f32, 5, optional: true, type: :float, default: -0.0)
      field(:neg_zero_f64, 6, optional: true, type: :double, default: -0.0)
      field(:pos_inf, 7, optional: true, type: :double, default: "inf")
      field(:neg_inf, 8, optional: true, type: :double, default: "-inf")
      field(:nan_val, 9, optional: true, type: :double, default: "nan")
      field(:host, 10, optional: true, type: :string, default: "localhost\n\"世界\"")
      field(:magic, 11, optional: true, type: :bytes, default: <<0x00, 0xFF, 0xFE>>)
      field(:color, 12, optional: true, type: RefClosedColor, enum: true)

      field(:explicit_color, 13,
        optional: true,
        type: RefClosedColor,
        enum: true,
        default: :CLOSED_COLOR_BLUE
      )

      field(:mode, 14, optional: true, type: RefOpenMode, enum: true, default: :OPEN_MODE_FAST)
      field(:palette, 15, repeated: true, type: RefClosedColor, enum: true)
      field(:labels, 16, repeated: true, type: RefConfig.LabelsEntry, map: true)
      field(:neg_enum, 17, optional: true, type: RefClosedNegFirst, enum: true)
      field(:nested, 18, optional: true, type: RefNestedDefaults)
    end

    test "supports closed enums and non-zero defaults in Tier 2 OmniBuf.Protobuf" do
      # 1. Empty struct (all explicit-presence fields nil) encodes to 0 bytes; get_field resolves defaults
      empty = OmniProtobuf.empty(RefConfig)
      assert OmniProtobuf.encode(empty) == <<>>
      assert OmniProtobuf.has_field?(empty, :timeout_ms) == false
      assert OmniProtobuf.has_field?(empty, :color) == false
      assert OmniProtobuf.get_field(empty, :timeout_ms) == 5000
      assert OmniProtobuf.get_field(empty, :offset) == -42
      assert OmniProtobuf.get_field(empty, :retries) == 3
      assert OmniProtobuf.get_field(empty, :enabled) == true
      assert <<OmniProtobuf.get_field(empty, :neg_zero_f32)::little-float-32>> == <<0, 0, 0, 128>>

      assert <<OmniProtobuf.get_field(empty, :neg_zero_f64)::little-float-64>> ==
               <<0, 0, 0, 0, 0, 0, 0, 128>>

      assert OmniProtobuf.get_field(empty, :pos_inf) == :infinity
      assert OmniProtobuf.get_field(empty, :neg_inf) == :neg_infinity
      assert OmniProtobuf.get_field(empty, :nan_val) == :nan
      assert OmniProtobuf.get_field(empty, :host) == "localhost\n\"世界\""
      assert OmniProtobuf.get_field(empty, :magic) == <<0x00, 0xFF, 0xFE>>
      assert OmniProtobuf.get_field(empty, :color) == :CLOSED_COLOR_RED
      assert OmniProtobuf.get_field(empty, :explicit_color) == :CLOSED_COLOR_BLUE
      assert OmniProtobuf.get_field(empty, :mode) == :OPEN_MODE_FAST
      assert OmniProtobuf.get_field(empty, :neg_enum) == :CLOSED_NEG_FIRST

      # 2. Replace mode decode of empty bytes resets all absent fields to declared defaults
      assert {:ok, dec_empty} = OmniProtobuf.decode(<<>>, RefConfig)
      assert dec_empty.timeout_ms == 5000
      assert dec_empty.offset == -42
      assert dec_empty.retries == 3
      assert dec_empty.enabled == true
      assert <<dec_empty.neg_zero_f32::little-float-32>> == <<0, 0, 0, 128>>
      assert <<dec_empty.neg_zero_f64::little-float-64>> == <<0, 0, 0, 0, 0, 0, 0, 128>>
      assert dec_empty.pos_inf == :infinity
      assert dec_empty.neg_inf == :neg_infinity
      assert dec_empty.nan_val == :nan
      assert dec_empty.host == "localhost\n\"世界\""
      assert dec_empty.magic == <<0x00, 0xFF, 0xFE>>
      assert dec_empty.color == :CLOSED_COLOR_RED
      assert dec_empty.explicit_color == :CLOSED_COLOR_BLUE
      assert dec_empty.mode == :OPEN_MODE_FAST
      assert dec_empty.neg_enum == :CLOSED_NEG_FIRST

      # 3. Present fields equal to default and explicit zero/+0.0/false/unknown closed enums emit on wire
      # Verify WireSint encoding for closed enum
      only_color =
        OmniProtobuf.encode(%{empty | color: :CLOSED_COLOR_RED})

      assert only_color ==
               IO.iodata_to_binary([
                 Wire.encode_tag(12, Wire.wire_sint()),
                 Wire.encode_varint(Wire.encode_zigzag(1))
               ])

      # Present equal-to-default values emit non-empty wire bytes (including string "inf"/"-inf"/"nan")
      equal_to_default = %RefConfig{
        empty
        | timeout_ms: 5000,
          enabled: true,
          neg_zero_f64: -0.0,
          pos_inf: "inf",
          neg_inf: "-inf",
          nan_val: "nan",
          color: :CLOSED_COLOR_RED
      }

      eq_bin = OmniProtobuf.encode(equal_to_default)
      assert byte_size(eq_bin) > 0
      assert {:ok, eq_dec} = OmniProtobuf.decode(eq_bin, RefConfig)
      assert eq_dec.timeout_ms == 5000
      assert eq_dec.enabled == true
      assert <<eq_dec.neg_zero_f64::little-float-64>> == <<0, 0, 0, 0, 0, 0, 0, 128>>
      assert eq_dec.pos_inf == :infinity
      assert eq_dec.neg_inf == :neg_infinity
      assert eq_dec.nan_val == :nan
      assert eq_dec.color == :CLOSED_COLOR_RED

      # Explicit zeros, false, +0.0, unknown positive/negative closed enums, repeated, map, nested
      pop = %RefConfig{
        empty
        | timeout_ms: 0,
          enabled: false,
          neg_zero_f32: 0.0,
          neg_zero_f64: 0.0,
          host: "",
          magic: <<>>,
          color: 99,
          explicit_color: -5,
          mode: 0,
          palette: [:CLOSED_COLOR_RED, :CLOSED_COLOR_BLUE, 42, -7],
          labels: %{
            "primary" => :CLOSED_MAP_TAG_PRIMARY,
            "future" => 77,
            "neg" => -9
          },
          neg_enum: -999,
          nested: OmniProtobuf.empty(RefNestedDefaults)
      }

      pop_bin = OmniProtobuf.encode(pop)
      assert {:ok, pop_dec} = OmniProtobuf.decode(pop_bin, RefConfig)
      assert pop_dec.timeout_ms == 0
      assert pop_dec.enabled == false
      assert <<pop_dec.neg_zero_f32::little-float-32>> == <<0, 0, 0, 0>>
      assert <<pop_dec.neg_zero_f64::little-float-64>> == <<0, 0, 0, 0, 0, 0, 0, 0>>
      assert pop_dec.host == ""
      assert pop_dec.magic == <<>>
      assert pop_dec.color == 99
      assert pop_dec.explicit_color == -5
      assert pop_dec.mode == :OPEN_MODE_UNSPECIFIED
      assert pop_dec.palette == [:CLOSED_COLOR_RED, :CLOSED_COLOR_BLUE, 42, -7]

      assert pop_dec.labels == %{
               "primary" => :CLOSED_MAP_TAG_PRIMARY,
               "future" => 77,
               "neg" => -9
             }

      assert pop_dec.neg_enum == -999
      # Empty nested submessage resolves its own absent defaults on replace decode
      assert pop_dec.nested.port == 8080
      assert pop_dec.nested.color == :CLOSED_COLOR_RED
      # Absent fields on pop_bin reset to declared defaults in replace mode
      assert pop_dec.offset == -42
      assert pop_dec.retries == 3
      assert pop_dec.pos_inf == :infinity

      # Merge mode preserves existing values when absent on wire, overwrites when present
      patch_bin = OmniProtobuf.encode(%{empty | timeout_ms: 0})
      assert {:ok, merged} = OmniProtobuf.merge(%{dec_empty | host: "custom"}, patch_bin)
      assert merged.timeout_ms == 0
      assert merged.host == "custom"
      assert merged.enabled == true
    end
  end

  describe "closed enums and non-zero defaults in Tier 1 (plugin, structs, getters, Opaque, escript)" do
    test "supports closed enums (local, nested, file-level, imported Editions & proto2, repeated, map, oneof)" do
      dep_editions = """
      edition = "2024";
      package depc;

      option features.enum_type = CLOSED;

      export enum ForeignClosed {
        FOREIGN_CLOSED_START = 10;
        FOREIGN_CLOSED_NEXT = 20;
      }

      export enum ForeignMapClosed {
        FOREIGN_MAP_CLOSED_ZERO = 0;
        FOREIGN_MAP_CLOSED_VIP = 2;
      }
      """

      dep_proto2 = """
      syntax = "proto2";
      package p2e;

      enum LegacyClosed {
        LEGACY_CLOSED_FIRST = 100;
        LEGACY_CLOSED_SECOND = 200;
      }
      """

      main_proto = """
      edition = "2024";
      package closed_main;

      import "dep_editions.proto";
      import "dep_proto2.proto";

      enum LocalClosed {
        option features.enum_type = CLOSED;
        LOCAL_CLOSED_RED = 1;
        LOCAL_CLOSED_BLUE = 2;
      }

      enum NegFirstClosed {
        option features.enum_type = CLOSED;
        NEG_FIRST_CLOSED_START = -5;
        NEG_FIRST_CLOSED_NEXT = 3;
      }

      message Holder {
        enum NestedClosed {
          option features.enum_type = CLOSED;
          NESTED_CLOSED_ALPHA = 7;
          NESTED_CLOSED_BETA = 8;
        }

        LocalClosed local_e = 1;
        LocalClosed local_explicit = 2 [default = LOCAL_CLOSED_BLUE];
        NegFirstClosed neg_first = 3;
        NestedClosed nested_e = 4;
        depc.ForeignClosed foreign_e = 5;
        p2e.LegacyClosed legacy_e = 6;
        repeated LocalClosed palette = 7;
        map<string, depc.ForeignMapClosed> tagged = 8;
        oneof pick {
          LocalClosed pick_closed = 9;
          int32 pick_int = 10;
        }
      }
      """

      files = %{
        "dep_editions.proto" => dep_editions,
        "dep_proto2.proto" => dep_proto2,
        "main.proto" => main_proto
      }

      prefix = "OmniBuf.EditionsTest.Closed"

      generate_and_compile!(
        files,
        ["dep_editions.proto", "dep_proto2.proto", "main.proto"],
        prefix
      )

      mod = mod!([prefix, "ClosedMain", "Holder"])
      op_mod = mod!([prefix, "ClosedMain", "Holder", "Opaque"])
      local_enum = mod!([prefix, "ClosedMain", "LocalClosed"])
      neg_enum = mod!([prefix, "ClosedMain", "NegFirstClosed"])

      assert local_enum.local_closed_red() == 1
      assert local_enum.local_closed_blue() == 2
      assert neg_enum.neg_first_closed_start() == -5

      for native? <- modes() do
        :ok = Native.set_enabled(native?)

        # Absent fields resolve to first declared enumerator (or explicit default)
        empty = struct(mod)
        assert mod.encode(empty) == <<>>
        assert mod.has_local_e?(empty) == false
        assert mod.get_local_e(empty) == 1
        assert mod.has_local_explicit?(empty) == false
        assert mod.get_local_explicit(empty) == 2
        assert mod.has_neg_first?(empty) == false
        assert mod.get_neg_first(empty) == -5
        assert mod.has_nested_e?(empty) == false
        assert mod.get_nested_e(empty) == 7
        assert mod.has_foreign_e?(empty) == false
        assert mod.get_foreign_e(empty) == 10
        assert mod.has_legacy_e?(empty) == false
        assert mod.get_legacy_e(empty) == 100

        empty_op = op_mod.new(<<>>)
        assert op_mod.has_local_e?(empty_op) == false
        assert op_mod.get_local_e(empty_op) == 1
        assert op_mod.has_local_explicit?(empty_op) == false
        assert op_mod.get_local_explicit(empty_op) == 2
        assert op_mod.has_neg_first?(empty_op) == false
        assert op_mod.get_neg_first(empty_op) == -5
        assert op_mod.has_nested_e?(empty_op) == false
        assert op_mod.get_nested_e(empty_op) == 7
        assert op_mod.has_foreign_e?(empty_op) == false
        assert op_mod.get_foreign_e(empty_op) == 10
        assert op_mod.has_legacy_e?(empty_op) == false
        assert op_mod.get_legacy_e(empty_op) == 100

        # Closed enum encodes as WireSint (wire type 1)
        single_bin = mod.encode(struct(mod, local_e: 1))

        assert single_bin ==
                 IO.iodata_to_binary([
                   Wire.encode_tag(1, Wire.wire_sint()),
                   Wire.encode_varint(Wire.encode_zigzag(1))
                 ])

        # Unknown positive and negative numeric values preserved across singular, repeated, map, oneof
        populated =
          struct(mod,
            local_e: 99,
            local_explicit: -17,
            neg_first: 0,
            nested_e: -42,
            foreign_e: 10,
            legacy_e: -100,
            palette: [1, 2, 42, -9],
            tagged: %{"vip" => 2, "future" => 77, "neg" => -11},
            pick: {:pick_closed, -88}
          )

        bin = mod.encode(populated)
        assert {:ok, ^populated} = mod.decode(bin)
        assert mod.has_local_e?(populated) == true
        assert mod.get_local_e(populated) == 99
        assert mod.get_neg_first(populated) == 0

        pop_op = op_mod.new(bin)
        assert op_mod.has_local_e?(pop_op) == true
        assert op_mod.get_local_e(pop_op) == 99
        assert op_mod.get_local_explicit(pop_op) == -17
        assert op_mod.get_neg_first(pop_op) == 0
        assert op_mod.get_nested_e(pop_op) == -42
        assert op_mod.get_foreign_e(pop_op) == 10
        assert op_mod.get_legacy_e(pop_op) == -100
        assert op_mod.get_palette(pop_op) == [1, 2, 42, -9]
        assert op_mod.get_tagged(pop_op) == %{"vip" => 2, "future" => 77, "neg" => -11}
        assert op_mod.get_pick(pop_op) == {:pick_closed, -88}
      end
    end

    test "supports non-zero defaults across all scalar/enum types, -0.0, inf/-inf/nan, escaped strings/bytes via escript E2E" do
      proto = """
      edition = "2024";
      package cfg;

      enum ClosedColor {
        option features.enum_type = CLOSED;
        CLOSED_COLOR_RED = 1;
        CLOSED_COLOR_BLUE = 2;
      }

      enum OpenMode {
        OPEN_MODE_UNSPECIFIED = 0;
        OPEN_MODE_FAST = 7;
      }

      message Settings {
        int32 timeout_ms = 1 [default = 5000];
        int64 offset = 2 [default = -42];
        uint32 retries = 3 [default = 3];
        uint64 max_bytes = 4 [default = 18446744073709551615];
        sint32 delta = 5 [default = -99];
        fixed32 fx32 = 6 [default = 123456];
        sfixed64 sfx64 = 7 [default = -9876543210];
        bool enabled = 8 [default = true];
        float neg_zero_f32 = 9 [default = -0.0];
        double neg_zero_f64 = 10 [default = -0.0];
        float pos_inf_f32 = 11 [default = inf];
        float neg_inf_f32 = 12 [default = -inf];
        float nan_f32 = 13 [default = nan];
        double pos_inf_f64 = 14 [default = inf];
        double neg_inf_f64 = 15 [default = -inf];
        double nan_f64 = 16 [default = nan];
        float finite_f32 = 17 [default = 1.5];
        double finite_f64 = 18 [default = -2.25];
        string host = 19 [default = "localhost\\n\\"世界\\"\\t\\\\"];
        bytes magic = 20 [default = "\\x00\\xff\\xfe\\n\\t\\"\\\\\\a\\b\\f\\r\\v\\?'\\377\\000abc"];
        ClosedColor color = 21;
        ClosedColor explicit_color = 22 [default = CLOSED_COLOR_BLUE];
        OpenMode mode = 23 [default = OPEN_MODE_FAST];
      }
      """

      prefix = "OmniBuf.EditionsTest.Defaults"

      {status, output, generated} =
        run_protoc_plugin!(%{"settings.proto" => proto}, ["settings.proto"], prefix)

      assert status == 0, "protoc plugin failed:\n#{output}"
      assert Map.has_key?(generated, "settings_omnibuf.ex")

      for {name, code} <- generated do
        Code.compile_string(code, name)
      end

      mod = mod!([prefix, "Cfg", "Settings"])
      op_mod = mod!([prefix, "Cfg", "Settings", "Opaque"])

      expected_magic =
        <<0x00, 0xFF, 0xFE, ?\n, ?\t, ?", ?\\, 0x07, 0x08, 0x0C, ?\r, 0x0B, ??, ?', 0xFF, 0x00,
          "abc">>

      for native? <- modes() do
        :ok = Native.set_enabled(native?)

        # 1. Empty struct encodes to 0 bytes; getters resolve absent fields to declared defaults
        empty = struct(mod)
        assert mod.encode(empty) == <<>>
        assert {:ok, dec_empty} = mod.decode(<<>>)
        assert dec_empty == empty

        assert mod.has_timeout_ms?(dec_empty) == false
        assert mod.get_timeout_ms(dec_empty) == 5000
        assert mod.get_offset(dec_empty) == -42
        assert mod.get_retries(dec_empty) == 3
        assert mod.get_max_bytes(dec_empty) == 18_446_744_073_709_551_615
        assert mod.get_delta(dec_empty) == -99
        assert mod.get_fx32(dec_empty) == 123_456
        assert mod.get_sfx64(dec_empty) == -9_876_543_210
        assert mod.has_enabled?(dec_empty) == false
        assert mod.get_enabled(dec_empty) == true
        assert <<mod.get_neg_zero_f32(dec_empty)::little-float-32>> == <<0, 0, 0, 128>>

        assert <<mod.get_neg_zero_f64(dec_empty)::little-float-64>> ==
                 <<0, 0, 0, 0, 0, 0, 0, 128>>

        assert mod.get_pos_inf_f32(dec_empty) == :infinity
        assert mod.get_neg_inf_f32(dec_empty) == :neg_infinity
        assert mod.get_nan_f32(dec_empty) == :nan
        assert mod.get_pos_inf_f64(dec_empty) == :infinity
        assert mod.get_neg_inf_f64(dec_empty) == :neg_infinity
        assert mod.get_nan_f64(dec_empty) == :nan
        assert mod.get_finite_f32(dec_empty) == 1.5
        assert mod.get_finite_f64(dec_empty) == -2.25
        assert mod.get_host(dec_empty) == "localhost\n\"世界\"\t\\"
        assert mod.get_magic(dec_empty) == expected_magic
        assert mod.has_color?(dec_empty) == false
        assert mod.get_color(dec_empty) == 1
        assert mod.get_explicit_color(dec_empty) == 2
        assert mod.get_mode(dec_empty) == 7

        # 2. Opaque getters on empty bytes resolve absent fields to declared defaults
        empty_op = op_mod.new(<<>>)
        assert op_mod.has_timeout_ms?(empty_op) == false
        assert op_mod.get_timeout_ms(empty_op) == 5000
        assert op_mod.has_enabled?(empty_op) == false
        assert op_mod.get_enabled(empty_op) == true
        assert <<op_mod.get_neg_zero_f32(empty_op)::little-float-32>> == <<0, 0, 0, 128>>

        assert <<op_mod.get_neg_zero_f64(empty_op)::little-float-64>> ==
                 <<0, 0, 0, 0, 0, 0, 0, 128>>

        assert op_mod.get_pos_inf_f64(empty_op) == :infinity
        assert op_mod.get_neg_inf_f64(empty_op) == :neg_infinity
        assert op_mod.get_nan_f64(empty_op) == :nan
        assert op_mod.get_host(empty_op) == "localhost\n\"世界\"\t\\"
        assert op_mod.get_magic(empty_op) == expected_magic
        assert op_mod.has_color?(empty_op) == false
        assert op_mod.get_color(empty_op) == 1
        assert op_mod.get_explicit_color(empty_op) == 2
        assert op_mod.get_mode(empty_op) == 7

        # 3. Present fields equal to declared default ARE emitted on wire and preserve presence
        equal_to_def =
          struct(mod,
            timeout_ms: 5000,
            enabled: true,
            neg_zero_f32: -0.0,
            neg_zero_f64: -0.0,
            pos_inf_f64: :infinity,
            neg_inf_f64: :neg_infinity,
            nan_f64: :nan,
            host: "localhost\n\"世界\"\t\\",
            magic: expected_magic,
            color: 1,
            explicit_color: 2,
            mode: 7
          )

        eq_bin = mod.encode(equal_to_def)
        assert byte_size(eq_bin) > 0
        assert {:ok, eq_dec} = mod.decode(eq_bin)
        assert mod.has_timeout_ms?(eq_dec) == true
        assert mod.get_timeout_ms(eq_dec) == 5000
        assert mod.has_enabled?(eq_dec) == true
        assert mod.get_enabled(eq_dec) == true
        assert mod.has_neg_zero_f32?(eq_dec) == true
        assert <<mod.get_neg_zero_f32(eq_dec)::little-float-32>> == <<0, 0, 0, 128>>
        assert mod.has_neg_zero_f64?(eq_dec) == true
        assert <<mod.get_neg_zero_f64(eq_dec)::little-float-64>> == <<0, 0, 0, 0, 0, 0, 0, 128>>
        assert mod.has_color?(eq_dec) == true
        assert mod.get_color(eq_dec) == 1
        # Absent fields in eq_bin reset to absent (nil) with declared defaults via getters
        assert mod.has_offset?(eq_dec) == false
        assert mod.get_offset(eq_dec) == -42

        # 4. Present explicit 0 / false / +0.0 / "" / <<>> emit on wire and override non-zero defaults
        explicit_zeros =
          struct(mod,
            timeout_ms: 0,
            enabled: false,
            neg_zero_f32: 0.0,
            neg_zero_f64: 0.0,
            host: "",
            magic: <<>>,
            color: 0,
            explicit_color: 0,
            mode: 0
          )

        z_bin = mod.encode(explicit_zeros)
        assert byte_size(z_bin) > 0
        assert {:ok, z_dec} = mod.decode(z_bin)
        assert mod.has_timeout_ms?(z_dec) == true
        assert mod.get_timeout_ms(z_dec) == 0
        assert mod.has_enabled?(z_dec) == true
        assert mod.get_enabled(z_dec) == false
        assert mod.has_neg_zero_f32?(z_dec) == true
        assert <<mod.get_neg_zero_f32(z_dec)::little-float-32>> == <<0, 0, 0, 0>>
        assert mod.has_neg_zero_f64?(z_dec) == true
        assert <<mod.get_neg_zero_f64(z_dec)::little-float-64>> == <<0, 0, 0, 0, 0, 0, 0, 0>>
        assert mod.has_host?(z_dec) == true
        assert mod.get_host(z_dec) == ""
        assert mod.has_magic?(z_dec) == true
        assert mod.get_magic(z_dec) == <<>>
        assert mod.has_color?(z_dec) == true
        assert mod.get_color(z_dec) == 0

        # Opaque reads present explicit zeros/+0.0/false and reverts to defaults when cleared to nil
        z_op = op_mod.new(z_bin)
        assert op_mod.has_timeout_ms?(z_op) == true
        assert op_mod.get_timeout_ms(z_op) == 0
        assert op_mod.has_enabled?(z_op) == true
        assert op_mod.get_enabled(z_op) == false
        assert <<op_mod.get_neg_zero_f64(z_op)::little-float-64>> == <<0, 0, 0, 0, 0, 0, 0, 0>>
        assert op_mod.has_color?(z_op) == true
        assert op_mod.get_color(z_op) == 0

        cleared_op =
          z_op
          |> op_mod.set_timeout_ms(nil)
          |> op_mod.set_enabled(nil)
          |> op_mod.set_neg_zero_f64(nil)
          |> op_mod.set_color(nil)

        assert op_mod.has_timeout_ms?(cleared_op) == false
        assert op_mod.get_timeout_ms(cleared_op) == 5000
        assert op_mod.has_enabled?(cleared_op) == false
        assert op_mod.get_enabled(cleared_op) == true

        assert <<op_mod.get_neg_zero_f64(cleared_op)::little-float-64>> ==
                 <<0, 0, 0, 0, 0, 0, 0, 128>>

        assert op_mod.has_color?(cleared_op) == false
        assert op_mod.get_color(cleared_op) == 1

        spliced = op_mod.marshal!(cleared_op)
        assert {:ok, s_dec} = mod.decode(spliced)
        assert mod.has_timeout_ms?(s_dec) == false
        assert mod.get_timeout_ms(s_dec) == 5000
        assert mod.has_enabled?(s_dec) == false
        assert mod.get_enabled(s_dec) == true
        assert mod.has_neg_zero_f64?(s_dec) == false
        assert <<mod.get_neg_zero_f64(s_dec)::little-float-64>> == <<0, 0, 0, 0, 0, 0, 0, 128>>
        assert mod.has_color?(s_dec) == false
        assert mod.get_color(s_dec) == 1
        # Untouched field in z_bin remained present
        assert mod.has_host?(s_dec) == true
        assert mod.get_host(s_dec) == ""
      end
    end
  end

  describe "proto3 optional and oneof feature inheritance" do
    test "generates explicit-presence fields (not synthetic oneofs) for proto3 optional" do
      proto = """
      syntax = "proto3";
      package p3opt;

      message P3Opt {
        int32 impl_x = 1;
        optional int32 opt_x = 2;
        optional bool opt_b = 3;
        oneof real_choice {
          int32 c_int = 4;
          string c_str = 5;
        }
      }
      """

      prefix = "OmniBuf.EditionsTest.P3"
      generate_and_compile!(%{"p3opt.proto" => proto}, ["p3opt.proto"], prefix)
      mod = mod!([prefix, "P3opt", "P3Opt"])

      assert struct(mod).impl_x == 0
      assert struct(mod).opt_x == nil
      assert struct(mod).opt_b == nil
      assert struct(mod).real_choice == nil
      assert length(mod.__omnibuf_oneofs__()) == 1

      for native? <- modes() do
        :ok = Native.set_enabled(native?)
        msg = struct(mod, impl_x: 0, opt_x: 0, opt_b: false, real_choice: {:c_int, 0})
        bin = mod.encode(msg)
        assert {:ok, ^msg} = mod.decode(bin)
      end
    end

    test "inherits FeatureSet overrides from OneofOptions to oneof branch fields" do
      req = %CodeGeneratorRequest{
        file_to_generate: ["oneof_inherit.proto"],
        proto_file: [
          %FileDescriptorProto{
            name: "oneof_inherit.proto",
            package: "oi",
            syntax: "editions",
            edition: :EDITION_2023,
            message_type: [
              %DescriptorProto{
                name: "M",
                oneof_decl: [
                  %OneofDescriptorProto{
                    name: "ch",
                    options: %OneofOptions{
                      features: %FeatureSet{
                        utf8_validation: :NONE
                      }
                    }
                  }
                ],
                field: [
                  %FieldDescriptorProto{
                    name: "s",
                    number: 1,
                    label: :LABEL_OPTIONAL,
                    type: :TYPE_STRING,
                    oneof_index: 0
                  }
                ]
              }
            ]
          }
        ]
      }

      resp = Generator.generate(req)
      assert resp.error =~ "utf8_validation = NONE"
    end
  end

  describe "negative validation tests for unsupported editions and rejected features" do
    test "rejects unsupported protobuf editions with clear error" do
      for bad_edition <- [0, :EDITION_UNKNOWN, 1003, 9999] do
        req = %CodeGeneratorRequest{
          file_to_generate: ["bad.proto"],
          proto_file: [
            %FileDescriptorProto{
              name: "bad.proto",
              syntax: "editions",
              edition: bad_edition
            }
          ]
        }

        resp = Generator.generate(req)
        assert is_binary(resp.error)
        assert resp.error =~ "unsupported protobuf edition"
        assert resp.supported_features == 3
        assert resp.minimum_edition == 1000
        assert resp.maximum_edition == 1002
      end
    end

    test "rejects field_presence = LEGACY_REQUIRED" do
      fds =
        compile_proto_to_fds!(%{
          "req.proto" => """
          edition = "2023";
          package lr;
          message M {
            int32 x = 1 [features.field_presence = LEGACY_REQUIRED];
          }
          """
        })

      resp =
        Generator.generate(%CodeGeneratorRequest{
          file_to_generate: ["req.proto"],
          proto_file: fds
        })

      assert resp.error =~ "LEGACY_REQUIRED"
    end

    test "rejects utf8_validation = NONE on singular, repeated, oneof, and map string fields" do
      cases = [
        {"singular_utf8.proto",
         """
         edition = "2023";
         package u1;
         message M {
           string s = 1 [features.utf8_validation = NONE];
         }
         """},
        {"repeated_utf8.proto",
         """
         edition = "2023";
         package u2;
         message M {
           repeated string s = 1 [features.utf8_validation = NONE];
         }
         """},
        {"oneof_utf8.proto",
         """
         edition = "2023";
         package u3;
         option features.utf8_validation = NONE;
         message M {
           oneof c {
             int32 a = 1;
             string s = 2;
           }
         }
         """},
        {"map_key_utf8.proto",
         """
         edition = "2023";
         package u4;
         option features.utf8_validation = NONE;
         message M {
           map<string, int32> m = 1;
         }
         """},
        {"map_val_utf8.proto",
         """
         edition = "2023";
         package u5;
         option features.utf8_validation = NONE;
         message M {
           map<int32, string> m = 1;
         }
         """}
      ]

      for {name, src} <- cases do
        fds = compile_proto_to_fds!(%{name => src})

        resp =
          Generator.generate(%CodeGeneratorRequest{
            file_to_generate: [name],
            proto_file: fds
          })

        assert resp.error =~ "utf8_validation = NONE",
               "expected utf8_validation = NONE rejection for #{name}, got: #{inspect(resp.error)}"
      end

      # File-level utf8_validation = NONE with NO string fields is allowed
      fds_no_str =
        compile_proto_to_fds!(%{
          "no_str_utf8.proto" => """
          edition = "2023";
          package u_ok;
          option features.utf8_validation = NONE;
          message M {
            int32 x = 1;
            bytes b = 2;
          }
          """
        })

      resp_ok =
        Generator.generate(%CodeGeneratorRequest{
          file_to_generate: ["no_str_utf8.proto"],
          proto_file: fds_no_str
        })

      assert resp_ok.error == nil
    end

    test "rejects malformed default values in synthetic Editions descriptors" do
      bad_req = %CodeGeneratorRequest{
        file_to_generate: ["bad_def.proto"],
        proto_file: [
          %FileDescriptorProto{
            name: "bad_def.proto",
            package: "bd",
            syntax: "editions",
            edition: :EDITION_2023,
            message_type: [
              %DescriptorProto{
                name: "M",
                field: [
                  %FieldDescriptorProto{
                    name: "x",
                    number: 1,
                    label: :LABEL_OPTIONAL,
                    type: :TYPE_INT32,
                    default_value: "not_an_int"
                  }
                ]
              }
            ]
          }
        ]
      }

      resp = Generator.generate(bad_req)
      assert resp.error =~ "invalid default"
    end

    test "rejects non-option extensions in Editions and allows custom option extensions" do
      # Non-option extension range + extend
      fds_bad =
        compile_proto_to_fds!(%{
          "ext_bad.proto" => """
          edition = "2023";
          package eb;
          message Base {
            int32 id = 1;
            extensions 100 to 199;
          }
          extend Base {
            string extra = 100;
          }
          """
        })

      resp_bad =
        Generator.generate(%CodeGeneratorRequest{
          file_to_generate: ["ext_bad.proto"],
          proto_file: fds_bad
        })

      assert resp_bad.error =~ "non-option extension"

      # Custom option extension is allowed (synthetic descriptor since descriptor.proto import varies)
      req_opt = %CodeGeneratorRequest{
        file_to_generate: ["ext_opt.proto"],
        proto_file: [
          %FileDescriptorProto{
            name: "ext_opt.proto",
            package: "eo",
            syntax: "editions",
            edition: :EDITION_2023,
            extension: [
              %FieldDescriptorProto{
                name: "my_opt",
                number: 50_001,
                label: :LABEL_OPTIONAL,
                type: :TYPE_STRING,
                extendee: ".google.protobuf.MessageOptions"
              }
            ],
            message_type: [
              %DescriptorProto{
                name: "Normal",
                field: [
                  %FieldDescriptorProto{
                    name: "id",
                    number: 1,
                    label: :LABEL_OPTIONAL,
                    type: :TYPE_INT32
                  }
                ]
              }
            ]
          }
        ]
      }

      resp_opt = Generator.generate(req_opt)
      assert resp_opt.error == nil
    end

    test "protoc CLI surfaces plugin errors cleanly with non-zero exit status" do
      {status, output, _generated} =
        run_protoc_plugin!(
          %{
            "bad_cli.proto" => """
            edition = "2023";
            package badcli;
            message M {
              int32 x = 1 [features.field_presence = LEGACY_REQUIRED];
            }
            """
          },
          ["bad_cli.proto"],
          "OmniBuf.EditionsTest.BadCli"
        )

      assert status != 0
      assert output =~ "LEGACY_REQUIRED"
    end
  end
end
