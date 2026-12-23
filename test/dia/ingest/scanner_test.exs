defmodule Dia.Ingest.ScannerTest do
  use Dia.DataCase, async: false

  alias Dia.Catalog
  alias Dia.DicomFixtures
  alias Dia.Ingest.{DicomReader, Scanner}

  test "indexes valid DICOM hierarchy concurrently and quarantines corrupt files without halting" do
    root = DicomFixtures.create_temp_archive!("scanner_test")
    on_exit(fn -> File.rm_rf!(root) end)

    study_uid = "1.2.826.0.1.3680043.8.498.1001"
    series_mr = "1.2.826.0.1.3680043.8.498.1001.1"
    series_ct = "1.2.826.0.1.3680043.8.498.2002.1"

    DicomFixtures.write_synthetic_dcm!(Path.join(root, "mr/slice1.dcm"), %{
      study_uid: study_uid,
      series_uid: series_mr,
      sop_uid: "1.2.826.0.1.3680043.8.498.1001.1.1",
      modality: "MR",
      body_part: "BRAIN",
      instance_number: "1"
    })

    DicomFixtures.write_synthetic_dcm!(Path.join(root, "mr/slice2.dcm"), %{
      study_uid: study_uid,
      series_uid: series_mr,
      sop_uid: "1.2.826.0.1.3680043.8.498.1001.1.2",
      modality: "MR",
      body_part: "BRAIN",
      instance_number: "2"
    })

    DicomFixtures.write_synthetic_dcm!(Path.join(root, "ct/chest1.dcm"), %{
      study_uid: "1.2.826.0.1.3680043.8.498.2002",
      series_uid: series_ct,
      sop_uid: "1.2.826.0.1.3680043.8.498.2002.1.1",
      modality: "CT",
      body_part: "CHEST",
      study_description: "Thorax CT",
      series_description: "Lung Window"
    })

    corrupt_path = Path.join(root, "corrupt_file.dcm")
    File.write!(corrupt_path, "not a valid dicom part 10 binary payload")
    File.write!(Path.join(root, ".hidden.dcm"), "ignored hidden file")

    {:ok, source} = Catalog.create_archive_source(%{name: "Lab C-MOVE", root_path: root})
    {:ok, completed} = Scanner.scan_sync(source.id)

    assert completed.status == "completed"
    assert completed.files_discovered == 4
    assert completed.files_indexed == 3
    assert completed.files_quarantined == 1

    stats = Catalog.catalog_stats()
    assert stats.studies == 2
    assert stats.series == 2
    assert stats.instances == 3
    assert stats.ingest_errors == 1

    [err] = Catalog.list_ingest_errors(source.id)
    assert String.ends_with?(err.file_path, "corrupt_file.dcm")

    # Idempotent re-scan does not duplicate records
    {:ok, rescanned} = Scanner.scan_sync(source.id)
    assert rescanned.files_indexed == 3
    assert Catalog.catalog_stats().instances == 3

    # Deleting the archive source prunes orphaned studies and series cleanly on SQLite
    {:ok, _} = Catalog.delete_archive_source(rescanned)
    final_stats = Catalog.catalog_stats()
    assert final_stats.archive_sources == 0
    assert final_stats.studies == 0
    assert final_stats.series == 0
    assert final_stats.instances == 0
  end

  test "enforces strict archive root boundary checks against path traversal" do
    root = DicomFixtures.create_temp_archive!("boundary_test")
    on_exit(fn -> File.rm_rf!(root) end)

    inside = Path.join(root, "sub/file.dcm")
    outside = Path.join(root, "../outside.dcm")

    assert DicomReader.safe_path?(inside, root)
    refute DicomReader.safe_path?(outside, root)
  end

  test "does not mark instances missing when the archive root is unavailable" do
    root = DicomFixtures.create_temp_archive!("missing_root_test")
    on_exit(fn -> File.rm_rf!(root) end)

    DicomFixtures.write_synthetic_dcm!(Path.join(root, "instance.dcm"), %{
      study_uid: "1.2.826.0.1.3680043.8.498.3001",
      series_uid: "1.2.826.0.1.3680043.8.498.3001.1",
      sop_uid: "1.2.826.0.1.3680043.8.498.3001.1.1"
    })

    {:ok, source} = Catalog.create_archive_source(%{name: "Missing Root", root_path: root})
    {:ok, _} = Scanner.scan_sync(source.id)
    [series] = Catalog.search_series()

    assert Catalog.mark_missing_instances(source.id, Path.join(root, "unavailable"), []) ==
             {:skipped, :root_unavailable}

    assert length(Catalog.list_instances_for_series(series.id)) == 1
  end

  test "keeps a study visible with an accurate count when one of two instances is missing" do
    root = DicomFixtures.create_temp_archive!("partial_study_test")
    on_exit(fn -> File.rm_rf!(root) end)

    first =
      DicomFixtures.write_synthetic_dcm!(Path.join(root, "slice1.dcm"), %{
        study_uid: "1.2.826.0.1.3680043.8.498.5001",
        series_uid: "1.2.826.0.1.3680043.8.498.5001.1",
        sop_uid: "1.2.826.0.1.3680043.8.498.5001.1.1"
      })

    DicomFixtures.write_synthetic_dcm!(Path.join(root, "slice2.dcm"), %{
      study_uid: "1.2.826.0.1.3680043.8.498.5001",
      series_uid: "1.2.826.0.1.3680043.8.498.5001.1",
      sop_uid: "1.2.826.0.1.3680043.8.498.5001.1.2"
    })

    {:ok, source} = Catalog.create_archive_source(%{name: "Partial Study", root_path: root})
    {:ok, _} = Scanner.scan_sync(source.id)

    assert [series] = Catalog.search_series()
    assert series.instance_count == 2
    assert series.study.instance_count == 2

    :ok = File.rm(first.path)
    {:ok, _} = Scanner.scan_sync(source.id)

    assert [series] = Catalog.search_series()
    assert series.instance_count == 1
    assert series.study.instance_count == 1
    assert length(Catalog.list_instances_for_series(series.id)) == 1
  end

  test "archive filter requires a present instance in the selected source" do
    root = DicomFixtures.create_temp_archive!("split_series")
    on_exit(fn -> File.rm_rf!(root) end)

    dir_a = Path.join(root, "a")
    dir_b = Path.join(root, "b")
    first = DicomFixtures.write_synthetic_dcm!(Path.join(dir_a, "slice1.dcm"))

    DicomFixtures.write_synthetic_dcm!(Path.join(dir_b, "slice2.dcm"), %{
      study_uid: first.study_uid,
      series_uid: first.series_uid,
      instance_number: "2"
    })

    {:ok, a} = Catalog.create_archive_source(%{name: "A", root_path: dir_a})
    {:ok, b} = Catalog.create_archive_source(%{name: "B", root_path: dir_b})
    {:ok, _} = Scanner.scan_sync(a.id)
    {:ok, _} = Scanner.scan_sync(b.id)

    filter_a = %{"archive_source_id" => to_string(a.id)}
    filter_b = %{"archive_source_id" => to_string(b.id)}
    assert [%{instance_count: 2}] = Catalog.search_series(filter_a)

    outside = Path.join(root, "slice1.dcm")
    File.rename!(first.path, outside)
    {:ok, _} = Scanner.scan_sync(a.id)

    assert Catalog.search_series(filter_a) == []
    assert [%{instance_count: 1}] = Catalog.search_series(filter_b)

    File.rename!(outside, first.path)
    {:ok, _} = Scanner.scan_sync(a.id)
    assert [%{instance_count: 2}] = Catalog.search_series(filter_a)
  end
end
