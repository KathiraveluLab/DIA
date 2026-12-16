
defmodule Dia.Repo.Migrations.AddMissingAtToInstances do
  use Ecto.Migration

  def change do
    alter table(:instances) do
      add :missing_at, :utc_datetime
    end
    
    create index(:instances, [:archive_source_id, :missing_at])
  end
end
