defmodule HoldfastEx.Repo.Migrations.AddGithubUsers do
  use Ecto.Migration

  def change do
    # GitHub's numeric id is who someone is (ADR 0020). A login can be renamed
    # and then taken by somebody else, so only dev logins stay unique by name.
    alter table(:users) do
      add :github_id, :bigint
    end

    create unique_index(:users, [:github_id])
    drop unique_index(:users, [:dev, :login])
    create unique_index(:users, [:login], where: "dev", name: :users_dev_login_index)
  end
end
