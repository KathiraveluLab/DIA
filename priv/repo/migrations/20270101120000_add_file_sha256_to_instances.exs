defmodule Dia.Repo.Migrations.AddFileSha256ToInstances do
  use Ecto.Migration

  def change do
    alter table(:instances) do
      add :file_sha256, :string
    end
  end
end
