defmodule Mix.Tasks.Dia.Scan do
  @shortdoc "Registers and scans a local DICOM directory without the web UI"
  @moduledoc """
  Registers a local DICOM archive directory, or reuses the existing archive
  source for the same path, and runs a synchronous scan.

      mix dia.scan /data/dicoms --name "Lab Archive"
      mix dia.scan /data/dicoms --json
      mix dia.scan --source-id 3

  Options:
    --name NAME        name used when creating a new archive source
    --source-id ID     rescan an already registered archive source
    --json             print machine-readable JSON
  """
  use Mix.Task

  alias Dia.CLI

  @switches [name: :string, source_id: :integer, json: :boolean]
  @usage "Usage: mix dia.scan <root_path> [--name NAME] [--json] | mix dia.scan --source-id ID [--json]"

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")

    {opts, positional, invalid} = OptionParser.parse(args, strict: @switches)

    if invalid != [] do
      Mix.raise("Invalid option(s): " <> Enum.map_join(invalid, ", ", fn {opt, _} -> opt end))
    end

    result =
      case {positional, opts[:source_id]} do
        {[], id} when is_integer(id) ->
          CLI.scan_source(id)

        {[path], nil} ->
          CLI.scan(path, Keyword.take(opts, [:name]))

        _ ->
          Mix.raise(@usage)
      end

    case result do
      {:ok, scan} ->
        if opts[:json] do
          Mix.shell().info(Jason.encode!(scan, pretty: true))
        else
          Mix.shell().info(CLI.format_scan(scan))
        end

      {:error, reason} ->
        Mix.raise(CLI.format_error(reason))
    end
  end
end
