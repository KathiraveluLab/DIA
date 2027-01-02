defmodule Dia.Ingest.DicomReaderTest do
  use ExUnit.Case, async: true

  alias Dia.DicomFixtures
  alias Dia.Ingest.DicomReader
  alias Dicom.{DataSet, Tag}

  @explicit_vr_le "1.2.840.10008.1.2.1"
  @mr_sop_class "1.2.840.10008.5.1.4.1.1.4"

  setup do
    root = DicomFixtures.create_temp_archive!("dicom_reader_test")
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  describe "read_metadata/1" do
    test "extracts Part 10 header metadata from a valid synthetic DICOM file", %{root: root} do
      fixture =
        DicomFixtures.write_synthetic_dcm!(Path.join(root, "valid_mr.dcm"), %{
          study_uid: "1.2.826.0.1.3680043.8.498.8101",
          series_uid: "1.2.826.0.1.3680043.8.498.8101.1",
          sop_uid: "1.2.826.0.1.3680043.8.498.8101.1.1",
          modality: "MR",
          body_part: "BRAIN",
          study_date: "20260410",
          series_number: "3",
          instance_number: "7",
          series_description: "Axial T1 Flair",
          rows: 16,
          columns: 12
        })

      assert {:ok, meta} = DicomReader.read_metadata(fixture.path)
      assert meta.file_path == fixture.path
      assert meta.file_size_bytes == File.stat!(fixture.path).size

      assert meta.file_sha256 ==
               Base.encode16(:crypto.hash(:sha256, File.read!(fixture.path)), case: :lower)

      assert meta.study_instance_uid == fixture.study_uid
      assert meta.series_instance_uid == fixture.series_uid
      assert meta.sop_instance_uid == fixture.sop_uid
      assert meta.sop_class_uid == @mr_sop_class
      assert meta.transfer_syntax_uid == @explicit_vr_le
      assert meta.modality == "MR"
      assert meta.body_part_examined == "BRAIN"
      assert meta.study_date == "20260410"
      assert meta.series_number == "3"
      assert meta.instance_number == "7"
      assert meta.series_description == "Axial T1 Flair"
      assert meta.rows == 16
      assert meta.columns == 12
      assert meta.number_of_frames == 1
      assert is_map(Jason.decode!(meta.metadata_json))
    end

    test "handles omitted optional tags without raising", %{root: root} do
      study_uid = "1.2.826.0.1.3680043.8.498.8102"
      series_uid = "1.2.826.0.1.3680043.8.498.8102.1"
      sop_uid = "1.2.826.0.1.3680043.8.498.8102.1.1"
      path = Path.join(root, "minimal.dcm")

      ds =
        DataSet.new()
        |> DataSet.put({0x0002, 0x0002}, :UI, @mr_sop_class)
        |> DataSet.put({0x0002, 0x0003}, :UI, sop_uid)
        |> DataSet.put({0x0002, 0x0010}, :UI, @explicit_vr_le)
        |> DataSet.put({0x0008, 0x0016}, :UI, @mr_sop_class)
        |> DataSet.put({0x0008, 0x0018}, :UI, sop_uid)
        |> DataSet.put({0x0020, 0x000D}, :UI, study_uid)
        |> DataSet.put({0x0020, 0x000E}, :UI, series_uid)
        |> DataSet.put({0x7FE0, 0x0010}, :OW, :binary.copy(<<0>>, 16))

      :ok = Dicom.write_file(ds, path)

      assert {:ok, meta} = DicomReader.read_metadata(path)
      assert meta.study_instance_uid == study_uid
      assert meta.series_instance_uid == series_uid
      assert meta.sop_instance_uid == sop_uid
      assert meta.modality == "OT"
      assert is_nil(meta.instance_number)
      assert is_nil(meta.series_description)
      assert is_nil(meta.body_part_examined)
      assert meta.number_of_frames == 1
    end

    test "trims trailing NUL padding from UI values", %{root: root} do
      # Odd-length UIDs are NUL-padded to even byte lengths in Part 10 encoding.
      odd_study_uid = "1.2.826.0.1.3680043.8.498.81031"
      odd_series_uid = "1.2.826.0.1.3680043.8.498.81031.1"
      odd_sop_uid = "1.2.826.0.1.3680043.8.498.81031.1.1"

      fixture =
        DicomFixtures.write_synthetic_dcm!(Path.join(root, "padded_ui.dcm"), %{
          study_uid: odd_study_uid,
          series_uid: odd_series_uid,
          sop_uid: odd_sop_uid
        })

      assert {:ok, meta} = DicomReader.read_metadata(fixture.path)
      assert meta.study_instance_uid == odd_study_uid
      assert meta.series_instance_uid == odd_series_uid
      assert meta.sop_instance_uid == odd_sop_uid
      assert meta.transfer_syntax_uid == @explicit_vr_le
      refute String.ends_with?(meta.study_instance_uid, <<0>>)
      refute String.ends_with?(meta.transfer_syntax_uid, <<0>>)
    end

    test "returns clean error tuples for missing, non-regular, non-DICOM, and corrupt files", %{
      root: root
    } do
      assert {:error, :enoent} = DicomReader.read_metadata(Path.join(root, "does_not_exist.dcm"))
      assert {:error, :not_a_regular_file} = DicomReader.read_metadata(root)

      short_text_path = Path.join(root, "short.txt")
      File.write!(short_text_path, "plain text")
      assert {:error, :unexpected_end} = DicomReader.read_metadata(short_text_path)

      bad_magic_path = Path.join(root, "notes.txt")
      File.write!(bad_magic_path, String.duplicate("A", 140))
      assert {:error, :invalid_preamble} = DicomReader.read_metadata(bad_magic_path)

      corrupt_path = Path.join(root, "truncated.dcm")
      File.write!(corrupt_path, :binary.copy(<<0>>, 128) <> "DICM" <> <<0x02, 0x00, 0x10, 0x00>>)
      assert {:error, _reason} = DicomReader.read_metadata(corrupt_path)

      no_study_path = Path.join(root, "missing_study_uid.dcm")

      ds =
        DataSet.new()
        |> DataSet.put({0x0002, 0x0002}, :UI, @mr_sop_class)
        |> DataSet.put({0x0002, 0x0003}, :UI, "1.2.826.0.1.3680043.8.498.8104.1.1")
        |> DataSet.put({0x0002, 0x0010}, :UI, @explicit_vr_le)
        |> DataSet.put({0x0008, 0x0018}, :UI, "1.2.826.0.1.3680043.8.498.8104.1.1")
        |> DataSet.put({0x0020, 0x000E}, :UI, "1.2.826.0.1.3680043.8.498.8104.1")

      :ok = Dicom.write_file(ds, no_study_path)
      assert {:error, :missing_study_uid} = DicomReader.read_metadata(no_study_path)
    end
  end

  describe "load_dataset/2 and load_part10_binary/2" do
    test "loads raw datasets and consistently remaps UIDs when deidentifying", %{root: root} do
      study_uid = "1.2.826.0.1.3680043.8.498.8200"
      series_uid = "1.2.826.0.1.3680043.8.498.8200.1"

      f1 =
        DicomFixtures.write_synthetic_dcm!(Path.join(root, "s1.dcm"), %{
          study_uid: study_uid,
          series_uid: series_uid,
          sop_uid: "#{series_uid}.1",
          patient_name: "SECRET^ALICE",
          patient_id: "PHI-01"
        })

      f2 =
        DicomFixtures.write_synthetic_dcm!(Path.join(root, "s2.dcm"), %{
          study_uid: study_uid,
          series_uid: series_uid,
          sop_uid: "#{series_uid}.2",
          patient_name: "SECRET^ALICE",
          patient_id: "PHI-01"
        })

      assert {:ok, raw_ds, %{}} = DicomReader.load_dataset(f1.path)
      assert DataSet.get(raw_ds, Tag.patient_name()) == "SECRET^ALICE"

      assert {:ok, raw_bin, %{}} = DicomReader.load_part10_binary(f1.path, deidentify: false)
      assert raw_bin == File.read!(f1.path)

      assert {:ok, deid_ds1, uid_map} =
               DicomReader.load_dataset(f1.path,
                 deidentify: true,
                 retain_uids: false,
                 uid_map: %{}
               )

      assert {:ok, deid_ds2, uid_map} =
               DicomReader.load_dataset(f2.path,
                 deidentify: true,
                 retain_uids: false,
                 uid_map: uid_map
               )

      assert DataSet.get(deid_ds1, {0x0012, 0x0062}) == "YES"
      assert DataSet.get(deid_ds1, Tag.study_instance_uid()) != study_uid

      assert DataSet.get(deid_ds1, Tag.study_instance_uid()) ==
               DataSet.get(deid_ds2, Tag.study_instance_uid())

      assert DataSet.get(deid_ds1, Tag.series_instance_uid()) ==
               DataSet.get(deid_ds2, Tag.series_instance_uid())

      assert DataSet.get(deid_ds1, Tag.sop_instance_uid()) !=
               DataSet.get(deid_ds2, Tag.sop_instance_uid())

      assert is_map(uid_map)
      assert {:error, :enoent} = DicomReader.load_dataset(Path.join(root, "missing.dcm"))
    end
  end

  describe "to_wado_metadata/3 and extract_frames/2" do
    test "builds WADO metadata with BulkDataURI and extracts one-based frames", %{root: root} do
      frame1 = :binary.copy(<<0x11>>, 16)
      frame2 = :binary.copy(<<0x22>>, 16)
      frame3 = :binary.copy(<<0x33>>, 16)
      path = Path.join(root, "multiframe.dcm")
      sop_uid = "1.2.826.0.1.3680043.8.498.8300.1.1"

      ds =
        DataSet.new()
        |> DataSet.put({0x0002, 0x0002}, :UI, @mr_sop_class)
        |> DataSet.put({0x0002, 0x0003}, :UI, sop_uid)
        |> DataSet.put({0x0002, 0x0010}, :UI, @explicit_vr_le)
        |> DataSet.put({0x0008, 0x0016}, :UI, @mr_sop_class)
        |> DataSet.put({0x0008, 0x0018}, :UI, sop_uid)
        |> DataSet.put({0x0020, 0x000D}, :UI, "1.2.826.0.1.3680043.8.498.8300")
        |> DataSet.put({0x0020, 0x000E}, :UI, "1.2.826.0.1.3680043.8.498.8300.1")
        |> DataSet.put({0x0028, 0x0002}, :US, <<1::little-16>>)
        |> DataSet.put({0x0028, 0x0004}, :CS, "MONOCHROME2")
        |> DataSet.put({0x0028, 0x0008}, :IS, "3")
        |> DataSet.put({0x0028, 0x0010}, :US, <<4::little-16>>)
        |> DataSet.put({0x0028, 0x0011}, :US, <<4::little-16>>)
        |> DataSet.put({0x0028, 0x0100}, :US, <<8::little-16>>)
        |> DataSet.put({0x0028, 0x0101}, :US, <<8::little-16>>)
        |> DataSet.put({0x0028, 0x0102}, :US, <<7::little-16>>)
        |> DataSet.put({0x0028, 0x0103}, :US, <<0::little-16>>)
        |> DataSet.put({0x7FE0, 0x0010}, :OB, frame1 <> frame2 <> frame3)

      :ok = Dicom.write_file(ds, path)

      bulk_url = "http://localhost:4000/frames"
      assert {:ok, wado_map} = DicomReader.to_wado_metadata(path, bulk_url)
      assert wado_map["7FE00010"]["BulkDataURI"] == bulk_url
      refute Map.has_key?(wado_map["7FE00010"], "InlineBinary")

      assert {:ok, [^frame1, ^frame3]} = DicomReader.extract_frames(path, [1, 3])
      assert {:error, _reason} = DicomReader.extract_frames(path, [99])
      assert {:error, :enoent} = DicomReader.extract_frames(Path.join(root, "nope.dcm"), [1])
    end
  end

  describe "safe_path?/2 archive boundary enforcement" do
    test "rejects paths that traverse a directory junction or symlink", %{root: root} do
      outside =
        Path.join(System.tmp_dir!(), "dia_issue9_outside_#{System.unique_integer([:positive])}")

      File.mkdir_p!(outside)
      link_path = Path.join(root, "linked")

      try do
        create_archive_link!(link_path, outside)

        # The path stays under the archive textually, but resolves outside.
        refute DicomReader.safe_path?(Path.join(link_path, "proof.txt"), root)
        refute DicomReader.safe_path?(Path.join(link_path, "nested/proof.txt"), root)

        assert DicomReader.safe_path?(Path.join(root, "real/file.dcm"), root)
      after
        remove_archive_link!(link_path)
        File.rm_rf(outside)
      end
    end

    test "rejects links even when the target stays inside the archive root", %{root: root} do
      target = Path.join(root, "realdir")
      File.mkdir!(target)
      link_path = Path.join(root, "linked")

      try do
        create_archive_link!(link_path, target)

        refute DicomReader.safe_path?(Path.join(link_path, "file.dcm"), root)
      after
        remove_archive_link!(link_path)
      end
    end
  end

  # Creates a directory junction on Windows (no admin rights needed) or a
  # symbolic link on Unix.
  defp create_archive_link!(link_path, target) do
    case :os.type() do
      {:win32, _} ->
        :os.cmd(String.to_charlist("cmd /c mklink /J \"#{link_path}\" \"#{target}\""))

      _ ->
        File.ln_s!(target, link_path)
    end
  end

  # Removes the link itself; `rmdir` deletes a junction without touching its target.
  defp remove_archive_link!(link_path) do
    case :os.type() do
      {:win32, _} -> :os.cmd(String.to_charlist("cmd /c rmdir \"#{link_path}\""))
      _ -> File.rm(link_path)
    end
  end
end
