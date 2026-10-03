defmodule FountRun.Repo.Migrations.SemanticExecuteStage do
  use Ecto.Migration
  @stages ~w(intake investigate plan write check iterate decide deliver semantic_intake semantic_execute semantic_plan semantic_extract semantic_reconcile semantic_validate semantic_persist)
  def up do
    stages = Enum.map_join(@stages, ",", &"'#{&1}'")
    for table <- ~w(fount_runs fount_run_steps) do
      execute "ALTER TABLE #{table} DROP CONSTRAINT #{table}_stage_check"
      execute "ALTER TABLE #{table} ADD CONSTRAINT #{table}_stage_check CHECK (stage IN (#{stages}))"
    end
  end
  def down do
    raise "semantic_execute cannot be removed while durable Runs may reference it"
  end
end
