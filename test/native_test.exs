defmodule OmniBuf.NativeTest do
  use ExUnit.Case, async: false

  alias OmniBuf.{Blind, Codec, Error, Native, Opaque, Wire}
  alias Omnibuf.Bench.{Location, Neighbor, PeerUpdate}

  defmodule Utf8TestSchema do
    use OmniBuf.Schema, name: "Utf8TestSchema"

    field(1, :name, :string)
    field(2, :tags, {:array, :string})
    field(3, :labels, {:map, :string, :uint32})
    field(4, :notes, {:map, :uint32, :string})
  end

  defmodule OptionalUtf8Schema do
    use OmniBuf.Schema, name: "OptionalUtf8Schema"

    field(1, :opt_name, :string, optional: true)

    oneof(:choice, [{2, :text, :string}, {3, :num, :uint32}])
  end

  defmodule BudgetUnknownSchema do
    use OmniBuf.Schema, name: "BudgetUnknownSchema"

    field(1, :id, :uint32)
    field(2, :flags, {:array, :bool})
  end

  setup do
    prev = Native.enabled?()

    on_exit(fn ->
      _ = Native.set_enabled(prev)
    end)

    :ok
  end

  test "runtime toggle switches cleanly between pure Elixir and Rust NIF" do
    assert :ok = Native.set_enabled(false)
    refute Native.enabled?()
    assert Native.mode() == :elixir

    if Native.loaded?() do
      assert :ok = Native.set_enabled(true)
      assert Native.enabled?()
      assert Native.mode() == :native
    else
      assert {:error, :not_loaded} = Native.set_enabled(true)
      assert Native.mode() == :elixir
    end
  end

  test "Rust NIF and pure Elixir produce identical wire bytes, structs, opaque splices, and blind JSON" do
    if Native.loaded?() do
      msg = %PeerUpdate{
        asn: 64_512,
        router_id: "edge-rtr-fra01.core.backbone.net",
        active: true,
        uptime_sec: 1_849_203,
        rssi_dbm: -62,
        cpu_load: 0.42875,
        tags: ["tier1", "ebgp"],
        prefixes: [167_772_160, 172_032_000],
        location: %Location{
          region: "eu-central-1",
          datacenter: "FRA-Equinix-FR5",
          city: "Frankfurt",
          rack: 42,
          latitude: 50.1109,
          longitude: 8.6821
        },
        neighbors: [
          %Neighbor{
            peer_asn: 3356,
            router: "ae0.fra1.level3.net",
            latency_us: 850,
            established: true
          }
        ],
        sequence: 9_876_543_210
      }

      :ok = Native.set_enabled(false)
      elx_bytes = PeerUpdate.encode(msg)
      elx_sd = PeerUpdate.encode(msg, self_describing: true)
      {:ok, elx_dec} = PeerUpdate.decode(elx_bytes)
      {:ok, elx_blind} = Blind.decode(elx_sd)
      {:ok, elx_json} = Blind.decode_json(elx_sd)

      elx_spliced =
        elx_bytes
        |> PeerUpdate.Opaque.new()
        |> PeerUpdate.Opaque.set_sequence(9_876_543_211)
        |> PeerUpdate.Opaque.marshal!()

      :ok = Native.set_enabled(true)
      nif_bytes = PeerUpdate.encode(msg)
      nif_sd = PeerUpdate.encode(msg, self_describing: true)
      {:ok, nif_dec} = PeerUpdate.decode(nif_bytes)
      {:ok, nif_blind} = Blind.decode(nif_sd)
      {:ok, nif_json} = Blind.decode_json(nif_sd)

      nif_spliced =
        nif_bytes
        |> PeerUpdate.Opaque.new()
        |> PeerUpdate.Opaque.set_sequence(9_876_543_211)
        |> PeerUpdate.Opaque.marshal!()

      assert nif_bytes == elx_bytes
      assert nif_sd == elx_sd
      assert nif_dec == elx_dec
      assert nif_blind == elx_blind
      assert Jason.decode!(nif_json) == Jason.decode!(elx_json)
      assert nif_spliced == elx_spliced
    end
  end

  test "invalid UTF-8 is rejected on encode in both pure Elixir and Rust NIF" do
    bad_utf8 = <<0xFF, 0xFE>>
    modes = if Native.loaded?(), do: [false, true], else: [false]

    for enabled? <- modes do
      :ok = Native.set_enabled(enabled?)

      # Top-level string field
      assert_raise ArgumentError, fn ->
        Utf8TestSchema.encode(%Utf8TestSchema{name: bad_utf8})
      end

      # Array of strings
      assert_raise ArgumentError, fn ->
        Utf8TestSchema.encode(%Utf8TestSchema{tags: ["ok", bad_utf8]})
      end

      # Map string key
      assert_raise ArgumentError, fn ->
        Utf8TestSchema.encode(%Utf8TestSchema{labels: %{bad_utf8 => 1}})
      end

      # Map string value
      assert_raise ArgumentError, fn ->
        Utf8TestSchema.encode(%Utf8TestSchema{notes: %{1 => bad_utf8}})
      end

      # Optional string and oneof string branch
      assert_raise ArgumentError, fn ->
        OptionalUtf8Schema.encode(%OptionalUtf8Schema{opt_name: bad_utf8})
      end

      assert_raise ArgumentError, fn ->
        OptionalUtf8Schema.encode(%OptionalUtf8Schema{choice: {:text, bad_utf8}})
      end
    end

    # Direct Codec helpers
    assert_raise ArgumentError, fn -> Codec.encode_element(:string, bad_utf8) end
    assert_raise ArgumentError, fn -> Codec.encode_array_value(:string, [bad_utf8]) end

    assert_raise ArgumentError, fn ->
      Codec.encode_map_value(:string, :uint32, %{bad_utf8 => 1})
    end
  end

  test "Opaque rejects split truncated WireSubMsg segments across ByteLen boundaries" do
    # Segment 1 claims field #1 WireString length=5 with only 2 bytes ("ab").
    # Segment 2 holds "cde" which would complete the string if naively concatenated.
    seg1 = IO.iodata_to_binary([Wire.encode_tag(1, 10), Wire.encode_varint(5), "ab"])
    seg2 = "cde"

    pkt =
      IO.iodata_to_binary([
        Wire.encode_tag(5, 12),
        Wire.encode_length_prefixed(seg1),
        Wire.encode_tag(5, 12),
        Wire.encode_length_prefixed(seg2)
      ])

    # Valid split segments must still merge cleanly.
    ok_seg1 = IO.iodata_to_binary([Wire.encode_tag(1, 0), Wire.encode_varint(10)])
    ok_seg2 = IO.iodata_to_binary([Wire.encode_tag(2, 10), Wire.encode_length_prefixed("hi")])

    ok_pkt =
      IO.iodata_to_binary([
        Wire.encode_tag(5, 12),
        Wire.encode_length_prefixed(ok_seg1),
        Wire.encode_tag(5, 12),
        Wire.encode_length_prefixed(ok_seg2)
      ])

    modes = if Native.loaded?(), do: [false, true], else: [false]

    for enabled? <- modes do
      :ok = Native.set_enabled(enabled?)
      assert {:error, %Error{}} = Opaque.extract_submsg(pkt, 5)
      assert {:ok, merged} = Opaque.extract_submsg(ok_pkt, 5)
      assert merged == ok_seg1 <> ok_seg2
    end

    # find_last_oneof also validates each WireSubMsg segment independently.
    assert {:error, %Error{}} = Opaque.find_last_oneof(pkt, %{5 => 12})
    assert {:ok, {:found, 5, 12, merged_oneof}} = Opaque.find_last_oneof(ok_pkt, %{5 => 12})
    assert merged_oneof == ok_seg1 <> ok_seg2
  end

  test "Opaque rejects malformed Field #0 bodies in scan, extract, oneof, and splice" do
    # Malformed Field #0: SchemaMeta field #1 (type_name) encoded as WireUint instead of WireString.
    bad_meta_body = IO.iodata_to_binary([Wire.encode_tag(1, 0), Wire.encode_varint(42)])

    bad_pkt =
      IO.iodata_to_binary([
        <<0x19>>,
        Wire.encode_length_prefixed(bad_meta_body),
        Wire.encode_tag(1, 0),
        Wire.encode_varint(99)
      ])

    replacement_small = [Wire.encode_tag(1, 0), Wire.encode_varint(100)]
    replacement_large = [Wire.encode_tag(100, 0), Wire.encode_varint(200)]

    modes = if Native.loaded?(), do: [false, true], else: [false]

    for enabled? <- modes do
      :ok = Native.set_enabled(enabled?)
      assert {:error, %Error{}} = Opaque.find_last(bad_pkt, 1, 0)
      assert {:error, %Error{}} = Opaque.find_all(bad_pkt, 1, 0)
      assert {:error, %Error{}} = Opaque.extract_submsg(bad_pkt, 2)
      assert {:error, %Error{}} = Opaque.splice(bad_pkt, %{})
      assert {:error, %Error{}} = Opaque.splice(bad_pkt, %{1 => replacement_small})
      assert {:error, %Error{}} = Opaque.splice(bad_pkt, %{100 => replacement_large})
    end

    assert {:error, %Error{}} = Opaque.find_last_oneof(bad_pkt, %{1 => 0})
  end

  test "NIF struct decode enforces DecodeBudget on unknown collections" do
    if Native.loaded?() do
      :ok = Native.set_enabled(true)

      # Single unknown WireArray<bool> exceeding DEFAULT_MAX_ELEMENTS (4_194_304)
      over_count = 4_194_305

      over_body =
        IO.iodata_to_binary([
          <<2>>,
          Wire.encode_varint(over_count),
          :binary.copy(<<0>>, over_count)
        ])

      over_pkt =
        IO.iodata_to_binary([Wire.encode_tag(99, 13), Wire.encode_length_prefixed(over_body)])

      assert {:error, %Error{reason: :element_limit_exceeded}} =
               BudgetUnknownSchema.decode(over_pkt)

      # Cumulative unknown arrays (3 * 1_500_000 = 4_500_000 > 4_194_304)
      chunk_count = 1_500_000

      chunk_body =
        IO.iodata_to_binary([
          <<2>>,
          Wire.encode_varint(chunk_count),
          :binary.copy(<<0>>, chunk_count)
        ])

      chunk_field =
        IO.iodata_to_binary([Wire.encode_tag(99, 13), Wire.encode_length_prefixed(chunk_body)])

      cum_pkt = chunk_field <> chunk_field <> chunk_field

      assert {:error, %Error{reason: :element_limit_exceeded}} =
               BudgetUnknownSchema.decode(cum_pkt)
    end
  end

  test "Opaque dispatches large binaries (>= 32 KiB) cleanly via DirtyCpu NIFs" do
    if Native.loaded?() do
      big_blob = :binary.copy("a", 40_000)
      sub_body = IO.iodata_to_binary([Wire.encode_tag(1, 0), Wire.encode_varint(777)])

      pkt =
        IO.iodata_to_binary([
          Wire.encode_tag(1, 11),
          Wire.encode_length_prefixed(big_blob),
          Wire.encode_tag(2, 0),
          Wire.encode_varint(11),
          Wire.encode_tag(2, 0),
          Wire.encode_varint(22),
          Wire.encode_tag(3, 12),
          Wire.encode_length_prefixed(sub_body)
        ])

      assert byte_size(pkt) >= 32_768

      :ok = Native.set_enabled(false)
      elx_last = Opaque.find_last(pkt, 2, 0)
      elx_all = Opaque.find_all(pkt, 2, 0)
      elx_sub = Opaque.extract_submsg(pkt, 3)

      :ok = Native.set_enabled(true)
      nif_last = Opaque.find_last(pkt, 2, 0)
      nif_all = Opaque.find_all(pkt, 2, 0)
      nif_sub = Opaque.extract_submsg(pkt, 3)

      assert nif_last == elx_last
      assert nif_all == elx_all
      assert nif_sub == elx_sub
      assert {:ok, ^sub_body} = nif_sub
    end
  end
end
