defmodule Dia.CLI do
  @moduledoc """
  Headless command-line operations backing the `mix dia.*` tasks.

  Every function returns `{:ok, data} | {:error, reason}` and never prints.
  The Mix tasks parse arguments, call into this module, and hand the result to
  the `format_*` helpers. Keeping the logic here (instead of an escript, which
  cannot reliably package the exqlite NIF from `priv/`) also leaves a clean path
  to an OTP release later.
  """

  alias Dia.{Albums, Catalog}
  alias Dia.Albums.{Album, ShareLink}
  alias Dia.Catalog.{ArchiveSource, IngestError, Series}
  alias Dia.Ingest.Scanner
  alias Dia.Kheops.{PublishJob, Publisher}

  @type result(t) :: {:ok, t} | {:error, term()}

  # Archive sources and scanning

  @doc """
  Registers a local DICOM directory, or reuses the existing archive source for
  the same expanded path, and runs a synchronous scan.

  Options: `:name` (only used when creating a new archive source).
  """
  @spec scan(String.t(), keyword()) :: result(map())
  def scan(path, opts \\ []) when is_binary(path) do
    expanded = Path.expand(path)

    source_result =
      case Enum.find(Catalog.list_archive_sources(), &(&1.root_path == expanded)) do
        nil ->
          Catalog.create_archive_source(%{
            name: source_name(opts, expanded),
            root_path: expanded
          })

        %ArchiveSource{} = existing ->
          {:ok, existing}
      end

    with {:ok, %ArchiveSource{} = source} <- source_result do
      run_scan(source.id)
    end
  end

  @doc """
  Rescans an already registered archive source.
  """
  @spec scan_source(integer()) :: result(map())
  def scan_source(source_id) when is_integer(source_id) do
    case Catalog.get_archive_source(source_id) do
      nil -> {:error, :source_not_found}
      %ArchiveSource{} -> run_scan(source_id)
    end
  end

  defp run_scan(source_id) do
    case Scanner.scan_sync(source_id) do
      {:ok, %ArchiveSource{} = source} ->
        errors =
          source.id
          |> Catalog.list_ingest_errors(10)
          |> Enum.map(&ingest_error_view/1)

        {:ok, %{source: source_view(source), errors: errors}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Catalog search

  @doc """
  Searches indexed series through `Dia.Catalog.search_series/1`.

  Filter keys: `"modality"`, `"body_part"`, `"institution"`, `"date_from"`,
  `"date_to"`, `"q"`, `"archive_source_id"`.
  """
  @spec query(map()) :: result([map()])
  def query(filters \\ %{}) when is_map(filters) do
    series =
      filters
      |> Catalog.search_series()
      |> Enum.map(&series_view/1)

    {:ok, series}
  end

  # Albums

  @doc """
  Creates an album and optionally attaches series to it.

  Options:
    * `:series_ids` - list of series ids (integers or numeric strings)
    * `:description` - album description
    * `:filter_json` - JSON object string (or map) stored as `query_filter_json`
    * `:deidentify_default` - boolean default for share links
  """
  @spec album_create(String.t(), keyword()) :: result(map())
  def album_create(name, opts \\ []) when is_binary(name) do
    with {:ok, series_ids} <- normalize_ids(Keyword.get(opts, :series_ids, [])),
         :ok <- validate_series_ids(series_ids),
         {:ok, filter_json} <- normalize_filter_json(Keyword.get(opts, :filter_json)) do
      attrs =
        %{"name" => name}
        |> put_if_present("description", Keyword.get(opts, :description))
        |> put_if_present("query_filter_json", filter_json)
        |> put_if_present("deidentify_default", Keyword.get(opts, :deidentify_default))

      case Albums.create_album(attrs, series_ids) do
        {:ok, %Album{} = album} -> {:ok, album_view(album)}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Exports an album cohort manifest as JSON or CSV.
  """
  @spec album_export(integer() | String.t(), String.t() | atom()) :: result(String.t())
  def album_export(album_id, format \\ "json") do
    with {:ok, %Album{} = album} <- fetch_album(album_id) do
      case to_string(format) do
        "json" -> {:ok, Jason.encode!(Albums.export_manifest_map(album), pretty: true)}
        "csv" -> {:ok, Albums.export_manifest_csv(album)}
        other -> {:error, {:invalid_format, other}}
      end
    end
  end

  # Mode B share links

  @doc """
  Creates a capability-scoped Mode B share link for an album.

  Options: `:label` (required), `:deidentify` (defaults to the album's
  `deidentify_default`), `:expires_hours` (positive integer; omitted means the
  link never expires).

  The returned map includes the `/dicomweb/albums/:token` URL, the OHIF launch
  URL, and a note that the Phoenix server must be running to serve the link.
  """
  @spec album_share(integer() | String.t(), keyword()) :: result(map())
  def album_share(album_id, opts \\ []) do
    with {:ok, %Album{} = album} <- fetch_album(album_id),
         {:ok, expires_at} <- normalize_expiry(Keyword.get(opts, :expires_hours)) do
      deidentify =
        case Keyword.get(opts, :deidentify) do
          nil -> album.deidentify_default
          value -> value
        end

      attrs = %{
        "label" => Keyword.get(opts, :label),
        "deidentify" => deidentify,
        "expires_at" => expires_at
      }

      case Albums.create_share_link(album, attrs) do
        {:ok, %ShareLink{} = link} -> {:ok, share_view(link)}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Lists all share links for an album, newest first.
  """
  @spec album_share_list(integer() | String.t()) :: result([map()])
  def album_share_list(album_id) do
    with {:ok, %Album{} = album} <- fetch_album(album_id) do
      links =
        album.share_links
        |> Enum.sort(fn a, b -> DateTime.compare(a.inserted_at, b.inserted_at) != :lt end)
        |> Enum.map(&share_view/1)

      {:ok, links}
    end
  end

  @doc """
  Revokes a share link.
  """
  @spec album_share_revoke(integer() | String.t()) :: result(map())
  def album_share_revoke(link_id) do
    with {:ok, id} <- parse_id(link_id) do
      try do
        link = Albums.get_share_link!(id)

        case Albums.revoke_share_link(link) do
          {:ok, %ShareLink{} = revoked} -> {:ok, share_view(revoked)}
          {:error, reason} -> {:error, reason}
        end
      rescue
        Ecto.NoResultsError -> {:error, :share_link_not_found}
      end
    end
  end

  # Mode A Kheops publishing

  @doc """
  Publishes an album to Kheops synchronously (`Dia.Kheops.Publisher.publish_sync/4`).

  Options:
    * `:base_url` - Kheops base URL (required by the changeset)
    * `:album_name` - remote album name (required by the changeset)
    * `:token` - bearer token (read by the task from an environment variable)
    * `:deidentify` - apply PS3.15 de-identification and UID remapping (default `true`)
    * `:req_options` / `:use_album_token_directly` - forwarded to the publisher

  Jobs that finish as `"partial_failure"` or `"failed"` are returned as
  `{:error, {:publish_failed, job}}`.
  """
  @spec album_publish(integer() | String.t(), keyword()) :: result(map())
  def album_publish(album_id, opts \\ []) when is_list(opts) do
    with {:ok, %Album{} = album} <- fetch_album(album_id) do
      attrs = %{
        "kheops_base_url" => Keyword.get(opts, :base_url),
        "kheops_album_name" => Keyword.get(opts, :album_name),
        "deidentify" => Keyword.get(opts, :deidentify, true)
      }

      publish_opts = Keyword.take(opts, [:req_options, :use_album_token_directly])

      case Publisher.publish_sync(album, attrs, Keyword.get(opts, :token), publish_opts) do
        {:ok, %PublishJob{status: "completed"} = job} -> {:ok, job_view(job)}
        {:ok, %PublishJob{} = job} -> {:error, {:publish_failed, job_view(job)}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Note printed alongside Mode B share links.
  """
  @spec mode_b_note(String.t()) :: String.t()
  def mode_b_note(token) do
    "Note: the Phoenix server must be running to serve /dicomweb/albums/#{token} to OHIF."
  end

  # Formatting

  @spec format_scan(map()) :: String.t()
  def format_scan(%{source: source, errors: errors}) do
    lines = [
      "Archive source ##{source.id} \"#{source.name}\"",
      "  path: #{source.root_path}",
      "  status: #{source.status}",
      "  files: #{source.files_discovered} discovered, #{source.files_indexed} indexed, #{source.files_quarantined} quarantined"
    ]

    lines =
      if source.last_error do
        lines ++ ["  last error: #{source.last_error}"]
      else
        lines
      end

    error_lines =
      case errors do
        [] ->
          []

        list ->
          ["  quarantined files (latest #{length(list)}):"] ++
            Enum.map(list, fn error ->
              "    - #{error.file_path}: #{error.error_reason}"
            end)
      end

    Enum.join(lines ++ error_lines, "\n")
  end

  @spec format_query([map()]) :: String.t()
  def format_query([]), do: "No series matched."

  def format_query(series_list) when is_list(series_list) do
    header =
      "ID\tMODALITY\tBODY PART\tSTUDY DATE\tINSTITUTION\tSTUDY UID\tSERIES UID\tDESCRIPTION"

    rows =
      Enum.map(series_list, fn series ->
        [
          series.series_id,
          series.modality || "-",
          series.body_part_examined || "-",
          series.study_date || "-",
          series.institution_name || "-",
          series.study_instance_uid,
          series.series_instance_uid,
          series.series_description || "-"
        ]
        |> Enum.map(&to_string/1)
        |> Enum.join("\t")
      end)

    Enum.join([header | rows], "\n")
  end

  @spec format_album(map()) :: String.t()
  def format_album(album) do
    modalities =
      case album.modalities do
        [] -> ""
        list -> " (#{Enum.join(list, ", ")})"
      end

    lines = [
      "Album ##{album.id} \"#{album.name}\": #{album.study_count} studies, #{album.series_count} series, #{album.instance_count} instances#{modalities}"
    ]

    lines =
      if album.description do
        lines ++ ["  description: #{album.description}"]
      else
        lines
      end

    lines =
      if album.query_filter_json do
        lines ++ ["  filter: #{album.query_filter_json}"]
      else
        lines
      end

    series_lines =
      Enum.map(album.series, fn series ->
        "  - series ##{series.id} #{series.modality || "-"} #{series.body_part_examined || "-"} (#{series.series_instance_uid})"
      end)

    Enum.join(lines ++ series_lines, "\n")
  end

  @spec format_share(map()) :: String.t()
  def format_share(share) do
    lines = [
      "Share link ##{share.id} \"#{share.label}\" (album ##{share.album_id})",
      "  token: #{share.token}",
      "  deidentify: #{share.deidentify}",
      "  expires_at: #{share.expires_at || "never"}",
      "  active: #{share.active}",
      "  DICOMweb: #{share.dicomweb_url}",
      "  OHIF config: #{share.ohif_config_url}",
      "  OHIF launch: #{share.ohif_launch_url}"
    ]

    lines =
      case share.revoked_at do
        nil -> lines
        revoked_at -> lines ++ ["  revoked_at: #{revoked_at}"]
      end

    Enum.join(lines ++ ["  #{share.note}"], "\n")
  end

  @spec format_share_list([map()]) :: String.t()
  def format_share_list([]), do: "No share links for this album."

  def format_share_list(links) when is_list(links) do
    links
    |> Enum.map(&format_share/1)
    |> Enum.join("\n\n")
  end

  @spec format_publish(map()) :: String.t()
  def format_publish(job) do
    lines = [
      "Kheops publish job ##{job.id}: #{job.status}",
      "  album: #{job.kheops_album_name} -> #{job.kheops_base_url}",
      "  uploaded: #{job.uploaded_count}/#{job.total_instances} (failed: #{job.failed_count})",
      "  deidentify: #{job.deidentify}"
    ]

    lines =
      if job.remote_share_url do
        lines ++ ["  share url: #{job.remote_share_url}"]
      else
        lines
      end

    lines =
      if job.error_log do
        lines ++ ["  errors:", "    " <> String.replace(job.error_log, "\n", "\n    ")]
      else
        lines
      end

    Enum.join(lines, "\n")
  end

  @spec format_error(term()) :: String.t()
  def format_error(%Ecto.Changeset{} = changeset) do
    details =
      changeset
      |> Ecto.Changeset.traverse_errors(fn {message, _opts} -> message end)
      |> Enum.map_join("; ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)

    if details == "", do: "Invalid input.", else: "Invalid input: #{details}"
  end

  def format_error(:source_not_found), do: "Archive source not found."
  def format_error(:album_not_found), do: "Album not found."
  def format_error(:share_link_not_found), do: "Share link not found."
  def format_error(:directory_not_found), do: "Directory not found."

  def format_error(:missing_token),
    do: "A Kheops bearer token is required. Set KHEOPS_TOKEN or pass --token-env VAR."

  def format_error(:invalid_expiry_hours),
    do: "--expires-hours must be a positive integer (or 'never')."

  def format_error(:invalid_filter_json), do: "--filter must be a JSON object."

  def format_error({:invalid_format, format}),
    do: "Unsupported manifest format: #{format} (use json or csv)."

  def format_error({:invalid_id, id}), do: "Invalid id: #{inspect(id)}"

  def format_error({:unknown_series_ids, ids}),
    do: "Unknown series id(s): #{Enum.join(ids, ", ")}"

  def format_error({:publish_failed, job}) do
    base =
      "Kheops publish #{job.status}: #{job.uploaded_count}/#{job.total_instances} uploaded, #{job.failed_count} failed."

    case job.error_log do
      log when is_binary(log) and log != "" -> base <> "\n" <> log
      _ -> base
    end
  end

  def format_error(reason) when is_binary(reason), do: reason
  def format_error(reason), do: "Error: #{inspect(reason)}"

  # Private helpers

  defp source_name(opts, expanded) do
    case Keyword.get(opts, :name) do
      name when is_binary(name) and name != "" ->
        name

      _ ->
        case Path.basename(expanded) do
          base when base in ["", ".", "/"] -> "Archive"
          base -> base
        end
    end
  end

  defp source_view(%ArchiveSource{} = source) do
    %{
      id: source.id,
      name: source.name,
      root_path: source.root_path,
      status: source.status,
      files_discovered: source.files_discovered,
      files_indexed: source.files_indexed,
      files_quarantined: source.files_quarantined,
      last_scanned_at: iso8601(source.last_scanned_at),
      last_error: source.last_error
    }
  end

  defp ingest_error_view(%IngestError{} = error) do
    %{
      file_path: error.file_path,
      error_reason: error.error_reason
    }
  end

  defp series_view(%Series{} = series) do
    study = series.study

    %{
      series_id: series.id,
      series_instance_uid: series.series_instance_uid,
      series_description: series.series_description,
      series_number: series.series_number,
      modality: series.modality,
      body_part_examined: series.body_part_examined,
      instance_count: series.instance_count,
      study_id: study.id,
      study_instance_uid: study.study_instance_uid,
      study_description: study.study_description,
      study_date: study.study_date,
      institution_name: study.institution_name,
      patient_id: study.patient_id,
      patient_name: study.patient_name
    }
  end

  defp album_view(%Album{} = album) do
    summary = Albums.album_summary(album)

    %{
      id: album.id,
      name: album.name,
      description: album.description,
      query_filter_json: album.query_filter_json,
      deidentify_default: album.deidentify_default,
      study_count: summary.study_count,
      series_count: summary.series_count,
      instance_count: summary.instance_count,
      modalities: summary.modalities,
      series: Enum.map(album.series, &series_brief/1)
    }
  end

  defp series_brief(%Series{} = series) do
    %{
      id: series.id,
      series_instance_uid: series.series_instance_uid,
      modality: series.modality,
      body_part_examined: series.body_part_examined,
      series_description: series.series_description,
      series_number: series.series_number
    }
  end

  defp share_view(%ShareLink{} = link) do
    dicomweb_url = endpoint_url() <> "/dicomweb/albums/" <> link.token
    config_url = dicomweb_url <> "/ohif-config.json"
    ohif_launch_url = "#{ohif_base_url()}/viewer?url=#{URI.encode_www_form(config_url)}"

    %{
      id: link.id,
      album_id: link.album_id,
      label: link.label,
      token: link.token,
      deidentify: link.deidentify,
      expires_at: iso8601(link.expires_at),
      revoked_at: iso8601(link.revoked_at),
      access_count: link.access_count,
      last_accessed_at: iso8601(link.last_accessed_at),
      active: ShareLink.active?(link),
      dicomweb_url: dicomweb_url,
      ohif_config_url: config_url,
      ohif_launch_url: ohif_launch_url,
      note: mode_b_note(link.token)
    }
  end

  defp job_view(%PublishJob{} = job) do
    %{
      id: job.id,
      album_id: job.album_id,
      status: job.status,
      kheops_base_url: job.kheops_base_url,
      kheops_album_name: job.kheops_album_name,
      kheops_album_id: job.kheops_album_id,
      remote_share_url: job.remote_share_url,
      deidentify: job.deidentify,
      total_instances: job.total_instances,
      uploaded_count: job.uploaded_count,
      failed_count: job.failed_count,
      error_log: job.error_log,
      started_at: iso8601(job.started_at),
      completed_at: iso8601(job.completed_at)
    }
  end

  defp endpoint_url do
    DiaWeb.Endpoint.url() |> String.trim_trailing("/")
  end

  defp ohif_base_url do
    Application.get_env(:dia, :ohif_viewer_url, "http://localhost:3000")
    |> String.trim_trailing("/")
  end

  defp fetch_album(album_id) do
    with {:ok, id} <- parse_id(album_id) do
      try do
        {:ok, Albums.get_album!(id)}
      rescue
        Ecto.NoResultsError -> {:error, :album_not_found}
      end
    end
  end

  defp parse_id(id) when is_integer(id), do: {:ok, id}

  defp parse_id(id) when is_binary(id) do
    case Integer.parse(String.trim(id)) do
      {value, ""} -> {:ok, value}
      _ -> {:error, {:invalid_id, id}}
    end
  end

  defp parse_id(other), do: {:error, {:invalid_id, other}}

  defp normalize_ids(ids) do
    ids
    |> List.wrap()
    |> Enum.reduce_while({:ok, []}, fn id, {:ok, acc} ->
      case parse_id(id) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} -> {:halt, {:error, {:invalid_id, id}}}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, values |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  defp validate_series_ids([]), do: :ok

  defp validate_series_ids(ids) do
    found = Catalog.list_series_by_ids(ids) |> Enum.map(& &1.id)

    case ids -- found do
      [] -> :ok
      missing -> {:error, {:unknown_series_ids, missing}}
    end
  end

  defp normalize_filter_json(nil), do: {:ok, nil}

  defp normalize_filter_json(filter) when is_binary(filter) do
    case Jason.decode(filter) do
      {:ok, %{} = decoded} -> {:ok, Jason.encode!(decoded)}
      _ -> {:error, :invalid_filter_json}
    end
  end

  defp normalize_filter_json(%{} = filter), do: {:ok, Jason.encode!(filter)}
  defp normalize_filter_json(_), do: {:error, :invalid_filter_json}

  defp normalize_expiry(nil), do: {:ok, nil}
  defp normalize_expiry("never"), do: {:ok, nil}
  defp normalize_expiry(""), do: {:ok, nil}

  defp normalize_expiry(hours) when is_integer(hours) and hours > 0 do
    expires_at = DateTime.utc_now(:second) |> DateTime.add(hours * 3600, :second)
    {:ok, expires_at}
  end

  defp normalize_expiry(hours) when is_binary(hours) do
    case Integer.parse(String.trim(hours)) do
      {value, ""} when value > 0 -> normalize_expiry(value)
      _ -> {:error, :invalid_expiry_hours}
    end
  end

  defp normalize_expiry(_), do: {:error, :invalid_expiry_hours}

  defp put_if_present(map, _key, nil), do: map
  defp put_if_present(map, key, value), do: Map.put(map, key, value)

  defp iso8601(nil), do: nil
  defp iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
end
