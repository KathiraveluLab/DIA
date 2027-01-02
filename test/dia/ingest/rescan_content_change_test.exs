defmodule Dia.Ingest.RescanContentChangeTest do
  use Dia.DataCase, async: false

  alias Dia.{Albums, Catalog, DicomFixtures}
  alias Dia.Ingest.{DicomReader, Scanner}

  test "album manifest reflects a file replaced under the same SOP Instance UID" do
    root = DicomFixtures.create_temp_archive!("rescan_content_change")
    on_exit(fn -> File.rm_rf!(root) end)

    path = Path.join(root, "slice1.dcm")

    attrs = %{
      study_uid: "1.2.826.0.1.3680043.8.498.7001",
      series_uid: "1.2.826.0.1.3680043.8.498.7001.1",
      sop_uid: "1.2.826.0.1.3680043.8.498.7001.1.1"
    }

    DicomFixtures.write_synthetic_dcm!(path, attrs)
    original_file = File.read!(path)

    {:ok, source} = Catalog.create_archive_source(%{name: "Rescan", root_path: root})
    {:ok, %{files_indexed: 1}} = Scanner.scan_sync(source.id)
    [series] = Catalog.search_series()
    {:ok, album} = Albums.create_album(%{name: "Shared cohort"}, [series.id])
    before = Albums.export_manifest_map(album).instances

    # Same UIDs and file size, different pixel values.
    replacement = :binary.copy(<<0x99, 0x01>>, 64)
    DicomFixtures.write_synthetic_dcm!(path, Map.put(attrs, :pixel_bytes, replacement))

    replaced_file = File.read!(path)
    assert replaced_file != original_file
    assert byte_size(replaced_file) == byte_size(original_file)
    assert {:ok, _} = DicomReader.read_metadata(path)

    {:ok, %{files_indexed: 1, files_quarantined: 0}} = Scanner.scan_sync(source.id)
    rescanned = Albums.export_manifest_map(Albums.get_album!(album.id)).instances

    assert [%{sop_instance_uid: uid}] = before
    assert [%{sop_instance_uid: ^uid}] = rescanned

    assert rescanned != before,
           "file contents changed on disk, but the album manifest is identical after the re-scan"

    # An unchanged file keeps its fingerprint.
    {:ok, _} = Scanner.scan_sync(source.id)
    assert Albums.export_manifest_map(album).instances == rescanned
  end
end
