defmodule SiwaServer.Repo.Migrations.AddPqSubjectPoliciesAndChallengeKind do
  use Ecto.Migration

  def change do
    create table(:siwa_pq_subject_policies, primary_key: false) do
      add :subject, :string, primary_key: true
      add :high_water_policy, :string, null: false

      timestamps(type: :utc_datetime)
    end

    create constraint(:siwa_pq_subject_policies, :siwa_pq_subject_policies_policy_check,
             check: "high_water_policy IN ('hybrid_both', 'pq_only')"
           )

    execute(
      """
      INSERT INTO siwa_pq_subject_policies (subject, high_water_policy, inserted_at, updated_at)
      SELECT
        subject,
        CASE
          WHEN BOOL_OR(policy = 'pq_only') THEN 'pq_only'
          ELSE 'hybrid_both'
        END AS high_water_policy,
        NOW() AT TIME ZONE 'UTC',
        NOW() AT TIME ZONE 'UTC'
      FROM agent_credentials
      GROUP BY subject
      ON CONFLICT (subject) DO UPDATE
        SET high_water_policy = CASE
              WHEN siwa_pq_subject_policies.high_water_policy = 'pq_only'
                   OR EXCLUDED.high_water_policy = 'pq_only'
              THEN 'pq_only'
              ELSE 'hybrid_both'
            END,
            updated_at = NOW() AT TIME ZONE 'UTC'
      """,
      "DELETE FROM siwa_pq_subject_policies"
    )

    alter table(:pq_enrollment_challenges) do
      add :kind, :string, null: false, default: "enroll"
    end

    create constraint(:pq_enrollment_challenges, :pq_enrollment_challenges_kind_check,
             check: "kind IN ('enroll', 'rotate')"
           )

    create index(:pq_enrollment_challenges, [:subject, :pq_key_id, :kind])
  end
end
