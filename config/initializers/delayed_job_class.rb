# frozen_string_literal: true

# Resolves the job_class stored in the handler YAML on the DB side (PostgreSQL).
Rails.application.config.to_prepare do
  Delayed::Job.class_eval do
    job_class_sql = "substring(handler from 'job_class: ([^\\n]+)')"

    scope :with_job_class, -> { select("#{table_name}.*, #{job_class_sql} AS job_class") }
    scope :for_job_class, ->(name) { where("#{job_class_sql} = ?", name) }
    scope :search_job_class, lambda { |term|
      where("#{job_class_sql} ILIKE ?", "%#{sanitize_sql_like(term)}%")
    }
  end
end
