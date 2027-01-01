defmodule Dia.CLITest do
  use Dia.DataCase, async: false

  alias Dia.{Albums, Catalog, CLI, DicomFixtures}
  alias Dia.Ingest.Scanner

  @mr_sop_uid "1.2.826.0.1.3680043.8.498.7001.1.1"

  setup do
    root = DicomFixtures.create_temp_archive!("cli_test")
    on_exit(fn -> File.rm_rf!(root) end)

    DicomFixtures.write_synthetic_dcm!(Path.join(root, "brain_mr.dcm"), %{
      study_uid: "1.2.826.0.1.3680043.8.498.7001",
      series_uid: "1.2.826.0.1.3680043.8.498.7001.1",
      sop_uid: @mr_sop_uid,
      modality: "MR",
      body_part: "BRAIN",
      study_date: "20260115",
      institution_name: "UAA Lab",
      study_description: "Glioma Baseline",
      series_description: "T1 Contrast"
    })

    DicomFixtures.write_synthetic_dcm!(Path.join(root, "chest_ct.dcm"), %{
      study_uid: "1.2.826.0.1.3680043.8.498.7002",
      series_uid: "1.2.826.0.1.3680043.8.498.7002.1",
      sop_uid: "1.2.826.0.1.3680043.8.498.7002.1.1",
      modality: "CT",
      body_part: "CHEST",
      study_date: "20260620",
      institution_name: "Anchorage Medical",
      study_description: "Pulmonary Screen",
      series_description: "Axial 1mm"
    })

    {:ok, source} = Catalog.create_archive_source(%{name: "CLI Archive", root_path: root})
    {:ok, _} = Scanner.scan_sync(source.id)

    series = Catalog.search_series(%{})
    mr = Enum.find(series, &(&1.modality == "MR"))
    ct = Enum.find(series, &(&1.modality == "CT"))

    %{root: root, source: source, mr: mr, ct: ct}
  end

  describe "scan/2 and scan_source/1" do
    test "registers a directory, quarantines bad files, and reuses the source on re-run" do
      dir = DicomFixtures.create_temp_archive!("cli_scan")
      on_exit(fn -> File.rm_rf!(dir) end)

      DicomFixtures.write_synthetic_dcm!(Path.join(dir, "slice.dcm"), %{
        study_uid: "1.2.826.0.1.3680043.8.498.7101",
        series_uid: "1.2.826.0.1.3680043.8.498.7101.1",
        sop_uid: "1.2.826.0.1.3680043.8.498.7101.1.1"
      })

      corrupt_path = Path.join(dir, "corrupt.dcm")
      File.write!(corrupt_path, "not a valid dicom part 10 binary payload")

      assert {:ok, scan} = CLI.scan(dir, name: "Headless Source")
      assert scan.source.name == "Headless Source"
      assert scan.source.status == "completed"
      assert scan.source.files_discovered == 2
      assert scan.source.files_indexed == 1
      assert scan.source.files_quarantined == 1

      assert [error] = scan.errors
      assert normalize_path(error.file_path) == normalize_path(corrupt_path)
      assert is_binary(error.error_reason)

      # re-running the same path reuses the registered source instead of creating another
      assert {:ok, again} = CLI.scan(dir)
      assert again.source.id == scan.source.id
      assert again.source.name == "Headless Source"
      assert length(Catalog.list_archive_sources()) == 2

      assert {:ok, rescanned} = CLI.scan_source(scan.source.id)
      assert rescanned.source.id == scan.source.id

      output = CLI.format_scan(scan)
      assert output =~ "Archive source ##{scan.source.id}"
      assert output =~ "1 indexed, 1 quarantined"
      assert output =~ "corrupt.dcm"
    end

    test "reports missing directories and unknown source ids" do
      missing =
        Path.join(System.tmp_dir!(), "dia_cli_missing_#{System.unique_integer([:positive])}")

      refute File.exists?(missing)

      assert {:error, %Ecto.Changeset{} = changeset} = CLI.scan(missing)
      assert CLI.format_error(changeset) =~ "root_path"

      assert {:error, :source_not_found} = CLI.scan_source(999_999)
      assert CLI.format_error(:source_not_found) == "Archive source not found."
    end
  end

  describe "query/1" do
    test "filters series by modality, date range, and text and formats output", %{mr: mr} do
      assert {:ok, [row]} = CLI.query(%{"modality" => "MR"})
      assert row.series_id == mr.id
      assert row.study_description == "Glioma Baseline"
      assert row.series_instance_uid == mr.series_instance_uid

      assert {:ok, [ct_row]} =
               CLI.query(%{
                 "modality" => "CT",
                 "date_from" => "2026-06-01",
                 "date_to" => "2026-12-31"
               })

      assert ct_row.body_part_examined == "CHEST"

      assert {:ok, [text_row]} = CLI.query(%{"q" => "Pulmonary"})
      assert text_row.modality == "CT"

      assert {:ok, []} = CLI.query(%{"q" => "no-such-study"})
      assert {:ok, all} = CLI.query(%{})
      assert length(all) == 2

      output = CLI.format_query(all)
      assert output =~ "MODALITY"
      assert output =~ "T1 Contrast"
      assert output =~ "Axial 1mm"
      assert output =~ "UAA Lab"
      assert CLI.format_query([]) == "No series matched."

      decoded = all |> Jason.encode!() |> Jason.decode!()

      assert Enum.any?(
               decoded,
               &(&1["modality"] == "MR" and &1["study_description"] == "Glioma Baseline")
             )
    end
  end

  describe "album_create/2 and album_export/2" do
    test "validates series ids and filter JSON, then stores the album", %{mr: mr, ct: ct} do
      assert {:error, {:unknown_series_ids, [999_999]}} =
               CLI.album_create("Bad", series_ids: [mr.id, 999_999])

      assert {:error, :invalid_filter_json} =
               CLI.album_create("Bad filter", series_ids: [mr.id], filter_json: "[1,2,3]")

      assert {:error, {:invalid_id, "abc"}} = CLI.album_create("Bad id", series_ids: ["abc"])

      assert {:ok, album} =
               CLI.album_create("Brain MR Cohort",
                 series_ids: [mr.id],
                 description: "Glioma baseline",
                 filter_json: ~s({"modality": "MR"}),
                 deidentify_default: true
               )

      assert album.name == "Brain MR Cohort"
      assert album.description == "Glioma baseline"
      assert album.series_count == 1
      assert album.instance_count == 1
      assert album.modalities == ["MR"]
      assert album.deidentify_default == true
      assert album.query_filter_json == ~s({"modality":"MR"})
      assert [series] = album.series
      assert series.id == mr.id

      formatted = CLI.format_album(album)
      assert formatted =~ "Album ##{album.id}"
      assert formatted =~ "Glioma baseline"
      assert formatted =~ "series ##{series.id}"

      # repeated / comma-separated ids are deduplicated
      assert {:ok, both} = CLI.album_create("Both", series_ids: [to_string(mr.id), mr.id, ct.id])
      assert both.series_count == 2
      assert Enum.sort(both.modalities) == ["CT", "MR"]
    end

    test "exports JSON and CSV manifests matching the Dia.Albums helpers", %{mr: mr} do
      {:ok, album} = CLI.album_create("Brain MR Cohort", series_ids: [mr.id])

      assert {:ok, json} = CLI.album_export(album.id, "json")
      decoded = Jason.decode!(json)
      assert decoded["name"] == "Brain MR Cohort"
      assert decoded["summary"]["instances"] == 1
      assert [instance] = decoded["instances"]
      assert instance["sop_instance_uid"] == @mr_sop_uid
      assert instance["modality"] == "MR"

      assert {:ok, csv} = CLI.album_export(album.id, :csv)

      assert csv =~
               "study_instance_uid,series_instance_uid,sop_instance_uid,modality,body_part_examined,study_date,file_size_bytes"

      assert csv =~ @mr_sop_uid

      persisted_album = Albums.get_album!(album.id)

      assert decoded ==
               Albums.export_manifest_map(persisted_album) |> Jason.encode!() |> Jason.decode!()

      assert {:error, :album_not_found} = CLI.album_export(999_999, "json")
      assert {:error, {:invalid_format, "xml"}} = CLI.album_export(album.id, "xml")
    end
  end

  describe "album_share/2, album_share_list/1, and album_share_revoke/1" do
    test "creates a Mode B link with expiry, OHIF URLs, de-identification, and server note", %{
      mr: mr
    } do
      {:ok, album} = CLI.album_create("Share Album", series_ids: [mr.id])

      assert {:ok, share} =
               CLI.album_share(album.id, label: "Collaborator OHIF Link", expires_hours: 24)

      assert share.label == "Collaborator OHIF Link"
      assert share.deidentify == false
      assert share.active == true
      assert is_binary(share.token)
      assert is_binary(share.expires_at)
      assert {:ok, expires_at, _} = DateTime.from_iso8601(share.expires_at)
      assert DateTime.compare(expires_at, DateTime.utc_now()) == :gt

      expected_dicomweb = DiaWeb.Endpoint.url() <> "/dicomweb/albums/" <> share.token
      assert share.dicomweb_url == expected_dicomweb
      assert share.ohif_config_url == expected_dicomweb <> "/ohif-config.json"

      expected_launch =
        "http://localhost:3000/viewer?url=" <>
          URI.encode_www_form(expected_dicomweb <> "/ohif-config.json")

      assert share.ohif_launch_url == expected_launch
      assert share.note =~ "Phoenix server must be running"
      assert share.note =~ share.token

      assert {:ok, resolved} = Albums.resolve_active_share_link(share.token)
      assert resolved.id == share.id

      formatted = CLI.format_share(share)
      assert formatted =~ "DICOMweb: #{expected_dicomweb}"
      assert formatted =~ "Note: the Phoenix server must be running"

      # explicit de-identify flag, no expiry
      assert {:ok, deid} = CLI.album_share(album.id, label: "De-ID Link", deidentify: true)
      assert deid.deidentify == true
      assert deid.expires_at == nil

      # album-level deidentify_default is inherited when the flag is not passed
      {:ok, deid_album} =
        CLI.album_create("De-ID Default", series_ids: [mr.id], deidentify_default: true)

      assert {:ok, inherited} = CLI.album_share(deid_album.id, label: "Inherited")
      assert inherited.deidentify == true

      assert {:error, :invalid_expiry_hours} =
               CLI.album_share(album.id, label: "Bad expiry", expires_hours: 0)

      assert {:error, changeset} = CLI.album_share(album.id, label: "   ")
      assert CLI.format_error(changeset) =~ "Invalid input"
      assert CLI.format_error(%Ecto.Changeset{}) == "Invalid input."
    end

    test "lists newest-first links, revokes them, and flags expired links", %{ct: ct} do
      {:ok, album} = CLI.album_create("Share List Album", series_ids: [ct.id])

      {:ok, first} = CLI.album_share(album.id, label: "First", expires_hours: 1)
      {:ok, second} = CLI.album_share(album.id, label: "Second")
      assert second.active == true

      assert {:ok, links} = CLI.album_share_list(album.id)
      assert Enum.sort(Enum.map(links, & &1.label)) == ["First", "Second"]
      assert CLI.format_share_list(links) =~ "First"
      assert CLI.format_share_list(links) =~ "Second"
      assert CLI.format_share_list([]) == "No share links for this album."

      assert {:ok, revoked} = CLI.album_share_revoke(first.id)
      assert revoked.active == false
      assert is_binary(revoked.revoked_at)
      assert {:error, :revoked} = Albums.resolve_active_share_link(first.token)
      assert CLI.format_share(revoked) =~ "revoked_at:"

      assert {:error, :share_link_not_found} = CLI.album_share_revoke(999_999)

      expired_at = DateTime.utc_now(:second) |> DateTime.add(-3600, :second)

      {:ok, expired_link} =
        Albums.create_share_link(Albums.get_album!(album.id), %{
          "label" => "Expired",
          "expires_at" => expired_at
        })

      assert {:error, :expired} = Albums.resolve_active_share_link(expired_link.token)

      assert {:ok, links} = CLI.album_share_list(album.id)
      expired_view = Enum.find(links, &(&1.id == expired_link.id))
      assert expired_view.active == false

      assert {:error, :album_not_found} = CLI.album_share_list(999_999)
      assert {:error, :album_not_found} = CLI.album_share(999_999, label: "Nope")
    end
  end

  describe "album_publish/2" do
    test "validates token and URL before publishing", %{mr: mr} do
      {:ok, album} = CLI.album_create("Publish Album", series_ids: [mr.id])

      assert {:error, :missing_token} =
               CLI.album_publish(album.id,
                 base_url: "https://kheops.example.org",
                 album_name: "CLI Cohort",
                 token: nil
               )

      assert {:error, changeset} =
               CLI.album_publish(album.id,
                 base_url: "not-a-url",
                 album_name: "CLI Cohort",
                 token: "tok"
               )

      assert CLI.format_error(changeset) =~ "kheops_base_url"
      assert CLI.format_error(:missing_token) =~ "KHEOPS_TOKEN"
      assert {:error, :album_not_found} = CLI.album_publish(999_999, token: "tok")
    end

    test "publishes through the Kheops client with a stubbed HTTP plug", %{mr: mr} do
      {:ok, album} = CLI.album_create("Publish Album", series_ids: [mr.id])

      parent = self()

      stub_plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        case conn.request_path do
          "/api/albums" ->
            send(parent, {:auth, Plug.Conn.get_req_header(conn, "authorization")})
            send(parent, {:album_name, Jason.decode!(body)["album_name"]})

            conn
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.send_resp(201, Jason.encode!(%{"album_id" => "alb_cli"}))

          "/api/studies" ->
            send(parent, {:stow_content_type, Plug.Conn.get_req_header(conn, "content-type")})
            send(parent, {:stow_body, body})

            conn
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.send_resp(200, Jason.encode!(%{"status" => "stored"}))
        end
      end

      assert {:ok, job} =
               CLI.album_publish(album.id,
                 base_url: "https://kheops.example.org",
                 album_name: "CLI Cohort",
                 deidentify: true,
                 token: "secret-cli-token",
                 req_options: [plug: stub_plug]
               )

      assert job.status == "completed"
      assert job.kheops_album_id == "alb_cli"
      assert job.remote_share_url == "https://kheops.example.org/albums/alb_cli"
      assert job.total_instances == 1
      assert job.uploaded_count == 1
      assert job.failed_count == 0
      assert job.deidentify == true

      assert_received {:auth, ["Bearer secret-cli-token"]}
      assert_received {:album_name, "CLI Cohort"}
      assert_received {:stow_content_type, [stow_content_type]}
      assert stow_content_type =~ ~s(multipart/related; type="application/dicom")
      assert_received {:stow_body, body}
      assert body =~ "Content-Type: application/dicom"

      refute Map.has_key?(job, :token)
      refute inspect(job) =~ "secret-cli-token"
      refute inspect(Dia.Kheops.list_publish_jobs(album.id)) =~ "secret-cli-token"

      formatted = CLI.format_publish(job)
      assert formatted =~ "completed"
      assert formatted =~ "1/1"
      assert formatted =~ "https://kheops.example.org/albums/alb_cli"
    end

    test "maps partial failures to an error result with the job", %{mr: mr, ct: ct} do
      {:ok, album} = CLI.album_create("Both", series_ids: [mr.id, ct.id])
      counter = :counters.new(1, [])

      stub_plug = fn conn ->
        {:ok, _body, conn} = Plug.Conn.read_body(conn)

        case conn.request_path do
          "/api/albums" ->
            conn
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.send_resp(201, Jason.encode!(%{"album_id" => "alb_partial"}))

          "/api/studies" ->
            :counters.add(counter, 1, 1)

            if :counters.get(counter, 1) == 1 do
              conn
              |> Plug.Conn.put_resp_content_type("application/json")
              |> Plug.Conn.send_resp(200, "{}")
            else
              conn
              |> Plug.Conn.put_resp_content_type("application/json")
              |> Plug.Conn.send_resp(500, Jason.encode!(%{"error" => "storage full"}))
            end
        end
      end

      assert {:error, {:publish_failed, job}} =
               CLI.album_publish(album.id,
                 base_url: "https://kheops.example.org",
                 album_name: "Partial CLI",
                 deidentify: false,
                 token: "token-123",
                 req_options: [plug: stub_plug]
               )

      assert job.status == "partial_failure"
      assert job.uploaded_count == 1
      assert job.failed_count == 1
      assert job.error_log =~ "500"

      message = CLI.format_error({:publish_failed, job})
      assert message =~ "partial_failure"
      assert message =~ "1/2 uploaded"
      assert message =~ "500"
    end
  end

  describe "mix dia.* task smoke tests" do
    test "mix dia.query prints human and JSON output and rejects unknown options", %{mr: mr} do
      with_mix_shell(fn ->
        run_task("dia.query", ["--modality", "MR"])
        assert_received {:mix_shell, :info, [output]}
        assert output =~ "MODALITY"
        assert output =~ "T1 Contrast"
        assert output =~ "UAA Lab"

        run_task("dia.query", ["--modality", "MR", "--json"])
        assert_received {:mix_shell, :info, [json_output]}
        assert [%{"modality" => "MR", "series_id" => series_id}] = Jason.decode!(json_output)
        assert series_id == mr.id

        assert_raise Mix.Error, ~r/Invalid option/, fn ->
          run_task("dia.query", ["--bogus"])
        end
      end)
    end

    test "mix dia.scan, dia.album.create, dia.album.export, and dia.album.share work end to end" do
      dir = DicomFixtures.create_temp_archive!("cli_task_e2e")
      on_exit(fn -> File.rm_rf!(dir) end)

      DicomFixtures.write_synthetic_dcm!(Path.join(dir, "mr.dcm"), %{
        study_uid: "1.2.826.0.1.3680043.8.498.7201",
        series_uid: "1.2.826.0.1.3680043.8.498.7201.1",
        sop_uid: "1.2.826.0.1.3680043.8.498.7201.1.1",
        modality: "MR",
        body_part: "BRAIN",
        study_description: "Task Scan Study",
        series_description: "Task Series"
      })

      out_path =
        Path.join(
          System.tmp_dir!(),
          "dia_cli_manifest_#{System.unique_integer([:positive])}.json"
        )

      on_exit(fn -> File.rm(out_path) end)

      with_mix_shell(fn ->
        run_task("dia.scan", [dir, "--name", "Task Scan Source"])
        assert_received {:mix_shell, :info, [scan_output]}
        assert scan_output =~ "Archive source #"
        assert scan_output =~ "1 indexed"

        run_task("dia.query", ["--q", "Task Scan Study", "--json"])
        assert_received {:mix_shell, :info, [query_json]}
        assert [%{"series_id" => series_id}] = Jason.decode!(query_json)

        run_task("dia.album.create", [
          "Task Album",
          "--series",
          "#{series_id}",
          "--description",
          "Created from task",
          "--filter",
          ~s({"modality":"MR"})
        ])

        assert_received {:mix_shell, :info, [album_output]}
        assert album_output =~ "Task Album"
        assert album_output =~ "Created from task"
        assert [_, album_id_str] = Regex.run(~r/Album #(\d+)/, album_output)

        run_task("dia.album.export", [album_id_str, "--format", "json", "--out", out_path])
        assert_received {:mix_shell, :info, [export_output]}
        assert export_output =~ "Wrote json manifest to #{out_path}"
        exported = out_path |> File.read!() |> Jason.decode!()
        assert exported["name"] == "Task Album"
        assert exported["summary"]["instances"] == 1

        run_task("dia.album.share", [
          album_id_str,
          "--label",
          "Task Link",
          "--expires-hours",
          "24"
        ])

        assert_received {:mix_shell, :info, [share_output]}
        assert share_output =~ "Task Link"
        assert share_output =~ "/dicomweb/albums/"
        assert share_output =~ "Phoenix server must be running"
        assert [_, link_id_str] = Regex.run(~r/Share link #(\d+)/, share_output)

        run_task("dia.album.share", ["--revoke", link_id_str])
        assert_received {:mix_shell, :info, [revoke_output]}
        assert revoke_output =~ "active: false"

        run_task("dia.album.share", ["--list", album_id_str, "--json"])
        assert_received {:mix_shell, :info, [list_json]}
        assert [%{"label" => "Task Link", "active" => false}] = Jason.decode!(list_json)
      end)
    end

    test "mix dia.album.publish reads the bearer token from the environment only" do
      env_name = "DIA_CLI_TEST_MISSING_TOKEN_ENV"

      with_mix_shell(fn ->
        System.delete_env(env_name)

        assert_raise Mix.Error, ~r/Environment variable #{env_name} is not set/, fn ->
          run_task("dia.album.publish", [
            "1",
            "--base-url",
            "https://kheops.example.org",
            "--album-name",
            "Task Publish",
            "--token-env",
            env_name
          ])
        end

        assert_raise Mix.Error, ~r/Usage: mix dia.album.publish/, fn ->
          run_task("dia.album.publish", ["1", "--base-url", "https://kheops.example.org"])
        end
      end)
    end
  end

  defp normalize_path(path) do
    path |> Path.expand() |> String.replace("\\", "/") |> String.downcase()
  end

  defp run_task(task, args) do
    Mix.Task.reenable(task)
    Mix.Task.run(task, args)
  end

  defp with_mix_shell(fun) do
    previous = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    try do
      fun.()
    after
      Mix.shell(previous)
    end
  end
end
