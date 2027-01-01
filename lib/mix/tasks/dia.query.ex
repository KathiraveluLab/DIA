defmodule Mix.Tasks.Dia.Query do
  @shortdoc "Searches indexed DICOM series from the command line"
  @moduledoc """
  Queries DIA's local metadata catalog using `Dia.Catalog.search_series/1`.

      mix dia.query --modality MR --q Glioma
      mix dia.query --from 2026-01-01 --to 2026-12-31 --json

  Options:
    --modality VALUE      modality filter (for example MR or CT)
    --body-part VALUE     body part examined filter
    --institution VALUE   institution name filter
    --from DATE           study date lower bound (YYYY-MM-DD or YYYYMMDD)
    --to DATE             study date upper bound (YYYY-MM-DD or YYYYMMDD)
    --q TEXT              free-text metadata search
    --source-id ID        restrict to a single archive source
    --json                print machine-readable JSON
  """
  use Mix.Task

  alias Dia.CLI

  @switches [
    modality: :string,
    body_part: :string,
    institution: :string,
    from: :string,
    to: :string,
    q: :string,
    source_id: :integer,
    json: :boolean
  ]

  @usage "Usage: mix dia.query [--modality ..] [--body-part ..] [--institution ..] [--from ..] [--to ..] [--q ..] [--source-id ..] [--json]"

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")

    {opts, positional, invalid} = OptionParser.parse(args, strict: @switches)

    cond do
      invalid != [] ->
        Mix.raise("Invalid option(s): " <> Enum.map_join(invalid, ", ", fn {opt, _} -> opt end))

      positional != [] ->
        Mix.raise(@usage)

      true ->
        filters =
          %{}
          |> put_present("modality", opts[:modality])
          |> put_present("body_part", opts[:body_part])
          |> put_present("institution", opts[:institution])
          |> put_present("date_from", opts[:from])
          |> put_present("date_to", opts[:to])
          |> put_present("q", opts[:q])
          |> put_present("archive_source_id", opts[:source_id])

        {:ok, series} = CLI.query(filters)

        if opts[:json] do
          Mix.shell().info(Jason.encode!(series, pretty: true))
        else
          Mix.shell().info(CLI.format_query(series))
        end
    end
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
