defmodule DiaWeb.ManifestControllerTest do
  use DiaWeb.ConnCase, async: false

  alias Dia.{Albums, Catalog, DicomFixtures}
  alias Dia.Ingest.Scanner

  setup do
    root = DicomFixtures.create_temp_archive!("manifest_controller_test")
    on_exit(fn -> File.rm_rf!(root) end)

    f1 =
      DicomFixtures.write_synthetic_dcm!(Path.join(root, "brain_mr.dcm"), %{
        study_uid: "1.2.826.0.1.3680043.8.498.9101",
        series_uid: "1.2.826.0.1.3680043.8.498.9101.1",
        sop_uid: "1.2.826.0.1.3680043.8.498.9101.1.1",
        modality: "MR",
        body_part: ~s(BRAIN, "T1"),
        study_date: "20260415"
      })

    {:ok, source} = Catalog.create_archive_source(%{name: "Manifest Archive", root_path: root})
    {:ok, _} = Scanner.scan_sync(source.id)

    [mr_series] = Catalog.search_series(%{"modality" => "MR"})

    {:ok, album} =
      Albums.create_album(
        %{
          "name" => "Brain T1 Cohort!",
          "description" => "Healthy test cohort",
          "query_filter_json" => Jason.encode!(%{"modality" => "MR"})
        },
        [mr_series.id]
      )

    {:ok, empty_album} = Albums.create_album(%{"name" => "---"})

    %{album: album, empty_album: empty_album, fixture: f1}
  end

  test "GET /albums/:id/manifest.json downloads structured album JSON", %{
    conn: conn,
    album: album,
    fixture: fixture
  } do
    conn = get(conn, ~p"/albums/#{album.id}/manifest.json")

    assert conn.status == 200
    assert hd(get_resp_header(conn, "content-type")) =~ "application/json"

    assert get_resp_header(conn, "content-disposition") == [
             ~s(attachment; filename="brain-t1-cohort-manifest.json")
           ]

    payload = Jason.decode!(conn.resp_body)
    assert payload["album_id"] == album.id
    assert payload["name"] == "Brain T1 Cohort!"
    assert payload["query_filter"] == %{"modality" => "MR"}
    assert payload["summary"]["studies"] == 1
    assert payload["summary"]["series"] == 1
    assert payload["summary"]["instances"] == 1

    [inst] = payload["instances"]
    assert inst["study_instance_uid"] == fixture.study_uid
    assert inst["series_instance_uid"] == fixture.series_uid
    assert inst["sop_instance_uid"] == fixture.sop_uid
    assert inst["modality"] == "MR"
    assert inst["file_sha256"] =~ ~r/\A[0-9a-f]{64}\z/
    assert inst["body_part_examined"] == ~s(BRAIN, "T1")
  end

  test "GET /albums/:id/manifest.csv downloads RFC 4180 escaped CSV", %{
    conn: conn,
    album: album,
    fixture: fixture
  } do
    conn = get(conn, ~p"/albums/#{album.id}/manifest.csv")

    assert conn.status == 200
    assert hd(get_resp_header(conn, "content-type")) =~ "text/csv"

    assert get_resp_header(conn, "content-disposition") == [
             ~s(attachment; filename="brain-t1-cohort-manifest.csv")
           ]

    lines = String.split(conn.resp_body, "\n", trim: true)
    assert length(lines) == 2

    assert hd(lines) ==
             "study_instance_uid,series_instance_uid,sop_instance_uid,modality,body_part_examined,study_date,file_size_bytes,file_sha256"

    row = Enum.at(lines, 1)
    assert String.contains?(row, fixture.sop_uid)
    assert row =~ ~r/,[0-9a-f]{64}\z/
    assert String.contains?(row, ~s("BRAIN, ""T1"""))
  end

  test "handles empty album exports cleanly with 200", %{
    conn: conn,
    empty_album: empty_album
  } do
    json_conn = get(conn, ~p"/albums/#{empty_album.id}/manifest.json")
    assert json_conn.status == 200

    assert get_resp_header(json_conn, "content-disposition") == [
             ~s(attachment; filename="dia-album-manifest.json")
           ]

    payload = Jason.decode!(json_conn.resp_body)

    assert payload["summary"] == %{
             "instances" => 0,
             "series" => 0,
             "studies" => 0,
             "total_bytes" => 0
           }

    assert payload["instances"] == []

    csv_conn = get(conn, ~p"/albums/#{empty_album.id}/manifest.csv")
    assert csv_conn.status == 200

    assert csv_conn.resp_body ==
             "study_instance_uid,series_instance_uid,sop_instance_uid,modality,body_part_examined,study_date,file_size_bytes,file_sha256\n"
  end

  test "returns 404 when album id does not exist", %{conn: conn} do
    assert_error_sent 404, fn ->
      get(conn, ~p"/albums/999999/manifest.json")
    end

    assert_error_sent 404, fn ->
      get(conn, ~p"/albums/999999/manifest.csv")
    end
  end
end
