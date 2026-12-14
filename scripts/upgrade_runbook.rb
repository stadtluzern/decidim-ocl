#!/usr/bin/env ruby
# frozen_string_literal: true

# Runbook for the Decidim 0.29.7 -> 0.31.9 upgrade (decidim.swiss#228), phases B and C of upgrade_steps.html.
#
#   scripts/upgrade_runbook.rb <env> status         # show all steps with their state
#   scripts/upgrade_runbook.rb <env> run            # run from the first step that is not done, stop on failure
#   scripts/upgrade_runbook.rb <env> redo <step>    # run one step again (asks for confirmation on once-steps)
#   scripts/upgrade_runbook.rb <env> reset          # start a fresh state.yml (old one is kept as state-<time>.yml)
#
# <env> is int, prod or dev. State and logs live in tmp/runbook/<env>/ (state.yml, <step>.log).
# RUNBOOK_DRY=1 prints the commands instead of running them.
#
# Step kinds:
#   cmd    shell command, run locally with the helpers from the guide (pod, r, rr, db); optional `expect` regex on its output
#   manual something a human does (ArgoCD sync, smoke test); the script asks whether it is done
#   once   like cmd, but not idempotent (sends mails, imports data): never re-run without typing the step id

require 'yaml'
require 'time'
require 'fileutils'
require 'open3'

UPGRADE_TASKS = %w[
  decidim:upgrade:attachments_cleanup
  decidim_proposals:upgrade:set_categories
  decidim:upgrade:clean:clean_deleted_users
  decidim:upgrade:fix_nickname_casing
  decidim:upgrade:fix_action_log
  decidim:upgrade:clean:remove_private_exports_attachments
  decidim:upgrade:remove_deleted_users_left_data
  decidim:upgrade:fix_deleted_private_follows
  decidim:upgrade:decidim_update_valuators
  decidim:upgrade:decidim_action_log_valuation_assignment
  decidim:upgrade:decidim_paper_trail_valuation_assignment
  decidim:upgrade:clean:invalid_private_exports
  decidim_surveys:upgrade:fix_survey_permissions
].freeze

TASK_PATTERN = 'taxonomies:(make_plan|import_all_plans|reset_counters)|upgrade:(attachments_cleanup|' \
               'clean:clean_deleted_users|fix_nickname_casing|fix_action_log|clean:remove_private_exports_attachments|' \
               'remove_deleted_users_left_data|fix_deleted_private_follows|decidim_update_valuators|' \
               'decidim_action_log_valuation_assignment|decidim_paper_trail_valuation_assignment|' \
               'clean:invalid_private_exports|user_groups:remove )|proposals:upgrade:set_categories|' \
               'surveys:upgrade:fix_survey_permissions'

JOB_CLASS = 'h[/job_class: (\S+)/, 1]'

# The 0.31 module drops decidim_reporting_proposals_category_valuators without converting it; admins reassign per taxonomy afterwards.
# One line per assignment plus the header (1 line = nothing to reassign, as on INT). Quoting as in the guide: db 'psql ... -c "..."'.
RP_CATEGORY_VALUATORS_EXPORT = <<~'CMD'.gsub(/\s*\n\s*/, ' ').strip
  mkdir -p dumps && db 'psql "$POSTGRES_DB" -c "\copy (select cv.id, cv.valuator_role_type, cv.valuator_role_id, c.id as category_id,
  c.name->>'"'"'de'"'"' as category, c.decidim_participatory_space_type, c.decidim_participatory_space_id
  from decidim_reporting_proposals_category_valuators cv join decidim_categories c on c.id = cv.decidim_category_id
  order by c.decidim_participatory_space_id) to stdout csv header"' > "dumps/rp-category-valuators-$ENV.csv"
  && wc -l "dumps/rp-category-valuators-$ENV.csv"
CMD

STEPS = [
  # Phase B
  { id: 'b-0-down', kind: :manual, desc: 'Deployment repo: 0-down on main, ArgoCD sync done, public URLs blocked' },
  { id: 'b-freeze-check', kind: :cmd, desc: 'Freeze baseline (compare with planning 10.1)',
    cmd: %q(rr 'cats = Decidim::Category.includes(:participatory_space).map { _1.participatory_space&.decidim_organization_id }.tally; Decidim::Organization.order(:id).each { |o| puts [o.host, Decidim::Scope.where(organization: o).count, Decidim::Area.where(organization: o).count, Decidim::ParticipatoryProcessType.where(organization: o).count, Decidim::AssembliesType.where(organization: o).count, cats.fetch(o.id, 0)].join(" | ") }') },
  # The dump is written to a file in the pod and fetched with fetch() (resumable, sha256 checked), never streamed straight through
  # `oc exec` or copied with `oc cp`: on 2026-12-14 a streamed dump was cut off twice on PROD (exit 0, gzip -t "unexpected end of file")
  # and `oc cp` of a 20 MB file failed three times with "unexpected EOF" on INT.
  { id: 'b-db-dump', kind: :cmd, desc: 'DB dump to dumps/ (written in the pod, fetched resumable, sha256 checked)',
    cmd: %q(mkdir -p dumps && f="dumps/stlu-$ENV-$(date +%F-%H%M).sql.gz" && db 'set -o pipefail; pg_dump -cOx "$POSTGRES_DB" | gzip -6 > /tmp/stlu-dump.sql.gz' && fetch postgresql-0 postgresql /tmp/stlu-dump.sql.gz "$f" && gzip -t "$f" && db 'rm -f /tmp/stlu-dump.sql.gz' && ls -lh "$f") },
  { id: 'b-db-restore-test', kind: :manual, desc: 'Dump restored into local Postgres 14, row counts equal (see guide)' },
  { id: 'b-dump-upload', kind: :manual, desc: 'DB dump (and the failed/retrying jobs exports) uploaded to Nextcloud /devruby/decidim, so others can restore if we are unavailable' },
  { id: 'b-s3-backup', kind: :cmd, desc: 'S3 bucket mirrored to dumps/s3-<env> (incremental after the phase A sync)',
    cmd: %q(mkdir -p dumps && s3 sync --delete --only-show-errors "s3://$(bucket)" "/dumps/s3-$ENV") },
  { id: 'b-s3-backup-check', kind: :cmd, desc: 'Object count of the mirror equals the bucket',
    cmd: %q(remote=$(s3 ls --recursive --summarize "s3://$(bucket)" | awk '/Total Objects/ {print $3}'); mirror=$(find "dumps/s3-$ENV" -type f | wc -l); echo "remote=$remote mirror=$mirror"; [ -n "$remote" ] && [ "$remote" = "$mirror" ]) },
  # Only jobs that are due count: PROD holds UpcomingMeetingNotificationJob rows scheduled days or months ahead (5 on 2026-12-14), which stay.
  { id: 'b-queue-drained', kind: :cmd, desc: 'No pending jobs left that are due now', expect: /\A0\Z/,
    cmd: %q(rr 'p Delayed::Job.where(failed_at: nil, cron: nil).where("run_at <= ?", Time.current).count') },
  { id: 'b-failed-jobs-export', kind: :cmd, desc: 'Export failed jobs to dumps/',
    cmd: %q(mkdir -p dumps && rr 'puts Delayed::Job.where.not(failed_at: nil).to_json' > "dumps/failed-jobs-$ENV-$(date +%F).json" && ls -lh dumps/failed-jobs-$ENV-*.json) },
  { id: 'b-rp-category-valuators-export', kind: :cmd, desc: 'Export reporting_proposals category evaluators to dumps/ (the 0.31 migration drops the table)',
    expect: %r{\A[1-9]\d* dumps/rp-category-valuators-\w+\.csv\Z}, cmd: RP_CATEGORY_VALUATORS_EXPORT },
  { id: 'b-delete-cron-rows', kind: :cmd, desc: 'Delete cron rows (db:migrate recreates them)',
    cmd: %q(rr 'p Delayed::Job.where.not(cron: nil).delete_all') },

  # Phase C
  { id: 'c-1-deploy', kind: :manual, desc: 'Deployment repo: 1-deploy on main, ArgoCD sync done, rails pod up' },
  { id: 'c-image', kind: :cmd, desc: 'Rails runs the new image', expect: /git-#{ENV.fetch('SHA', '\h{40}')}\Z/,
    cmd: %q(oc get deploy rails -o jsonpath='{.spec.template.spec.containers[?(@.name=="rails")].image}') },
  { id: 'c-workers-stopped', kind: :cmd, desc: 'delayed-job and metrics-exporter scaled to 0', expect: /\A0 0\Z/,
    cmd: %q(oc get deploy delayed-job rails-metrics-exporter -o jsonpath='{.items[*].spec.replicas}') },
  { id: 'c-migration-logs', kind: :cmd, desc: 'migrate-database init container log',
    cmd: %q(oc logs "$(pod)" -c migrate-database --tail=50) },
  { id: 'c-data-migrate', kind: :cmd, desc: 'Data migrations', cmd: 'r data:migrate' },
  { id: 'c-data-migrations-check', kind: :cmd, desc: 'All 11 data migrations, including initiatives', expect: /20260208135004/,
    cmd: %q(rr 'puts ActiveRecord::Base.connection.select_values("select version from data_migrations order by version")') },
  { id: 'c-tasks-present', kind: :cmd, desc: 'All 17 one-time tasks exist', expect: /\A17\Z/,
    cmd: %(r -AT | grep -cE '#{TASK_PATTERN}') },
  { id: 'c-revoke-sms-present', kind: :cmd, desc: 'decidim:verifications:revoke:sms exists', expect: /\A1\Z/,
    cmd: %q(r -AT | grep -c 'decidim:verifications:revoke:sms') },
  { id: 'c-make-plan', kind: :cmd, desc: 'Generate taxonomy plans', cmd: 'r decidim:taxonomies:make_plan' },
  { id: 'c-plans-copy-out', kind: :cmd, desc: 'Copy generated plans to plans/generated',
    cmd: %q(rm -rf plans/generated && oc cp -c rails "$(pod)":/app-src/tmp/taxonomies plans/generated && ls plans/generated) },
  { id: 'c-plans-transform', kind: :cmd, desc: "Apply the tenants' taxonomy changes to the plans (deinklima T1-T6, Köniz K1-K6) and put them back into the pod",
    cmd: %q(rm -rf plans/transformed && scripts/transform_taxonomy_plans.rb plans/generated plans/transformed && for f in plans/transformed/*_plan.json; do oc cp -c rails "$f" "$(pod)":/app-src/tmp/taxonomies/"$(basename "$f")" || exit 1; done && echo "copied $(ls plans/transformed/*_plan.json | wc -l) plans to the pod") },
  { id: 'c-plans-check', kind: :manual, desc: 'Transform report read (every "!!" and "NOT FOUND" explained); transformed plans look complete, all other tenants and roots imported 1:1 (planning 10.2, A2)' },
  { id: 'c-import-plans', kind: :once, desc: 'Import taxonomy plans', cmd: 'r decidim:taxonomies:import_all_plans' },
  { id: 'c-reset-counters', kind: :cmd, desc: 'Reset taxonomy counters', cmd: 'r decidim:taxonomies:reset_counters' },
  { id: 'c-results-copy-out', kind: :cmd, desc: 'Copy import results to plans/result, check for errors', expect: /\Aclean\Z/,
    cmd: %q(rm -rf plans/result && oc cp -c rails "$(pod)":/app-src/tmp/taxonomies plans/result >&2 && (grep -il error plans/result/*_result.json || echo clean)) },
  *UPGRADE_TASKS.map { |task| { id: "c-#{task.split(':').last.tr('_', '-')}", kind: :cmd, desc: task, cmd: "r #{task}" } },
  # Decidim 0.31 reads open/anonymous/announcement/dates from the survey, the 0.29 values sit in the component settings and
  # are not migrated: without this every survey is closed. Idempotent (only surveys with allow_responses NULL). Dry run first:
  # scripts/migrate_survey_settings.rb without APPLY=1.
  { id: 'c-migrate-survey-settings', kind: :cmd, desc: 'Copy the old survey settings (open, anonymous, announcement, dates) onto the surveys',
    expect: /APPLIED: \d+ surveys/,
    cmd: %q(oc exec -i -c rails "$(pod)" -- env APPLY=1 bundle exec rails runner - < scripts/migrate_survey_settings.rb) },
  # The 0.31 migration copies the home page link (organization cta_button_path) into the hero block as it is; ImpulsKöniz has `users/sign_in`
  # without a leading slash. Idempotent. Dry run: scripts/fix_hero_cta_paths.rb without APPLY=1.
  { id: 'c-fix-hero-cta-paths', kind: :cmd, desc: 'Add the leading / to relative home page links in the hero blocks',
    expect: /APPLIED: \d+ hero/,
    cmd: %q(oc exec -i -c rails "$(pod)" -- env APPLY=1 bundle exec rails runner - < scripts/fix_hero_cta_paths.rb) },
  # The deinklima title banner is an HTML block with inline styles that 0.31 sanitizes away (#237). The layout is in
  # app/packs/stylesheets/extra/hintergrundbild.scss (in the image); this moves the stored HTML to classes + <img>. Idempotent.
  # Dry run: scripts/fix_hintergrundbild_banner.rb without APPLY=1.
  { id: 'c-fix-hintergrundbild-banner', kind: :cmd, desc: 'deinklima title banner: inline styles to CSS classes (decidim.swiss#237)',
    expect: /APPLIED: \d+ banner/,
    cmd: %q(oc exec -i -c rails "$(pod)" -- env APPLY=1 bundle exec rails runner - < scripts/fix_hintergrundbild_banner.rb) },
  # Rack::Attack bans the IP after failed logins. It is off for the smoke test (INT: real users, shared office IP; PROD: the
  # team is on the allowlist during the deployment) and switched on again in the d- steps (deployment repo: rack-attack-off, 3-cleanup).
  { id: 'c-rack-attack-off', kind: :manual, desc: 'Deployment repo: rack-attack-off on main, ArgoCD sync done, rails pod up (temporary)' },
  { id: 'c-rack-attack-off-check', kind: :cmd, desc: 'Rack::Attack is off', expect: /\Afalse\Z/,
    cmd: %q(oc get deploy rails -o jsonpath='{.spec.template.spec.containers[?(@.name=="rails")].env[?(@.name=="ENABLE_RACK_ATTACK")].value}') },
  { id: 'c-smoke-test', kind: :manual, desc: 'Smoke test per tenant (login, filters, survey, initiative, upload, export)' },
  { id: 'c-go-no-go', kind: :manual, desc: 'GO decision taken (last point for rollback without side effects)' },
  { id: 'c-revoke-sms', kind: :once, desc: 'Revoke SMS authorizations', cmd: 'r decidim:verifications:revoke:sms' },
  { id: 'c-user-groups-remove', kind: :once, desc: 'Convert user groups (queues mails)', cmd: 'r decidim:upgrade:user_groups:remove' },
  # Planning 10.2 C2: user group mails only for Winterthur (kooperation.winterthur.ch). Matching the host, not
  # tenant_type: the inactive gemeinsamer.space also has tenant_type winterthur (DEV rehearsal: 6 of 13 mails).
  { id: 'c-suppress-user-group-mails', kind: :once, desc: 'Delete queued user group mails except Winterthur',
    cmd: %q(rr 'keep = Decidim::Organization.select { _1.host.include?("winterthur") }.map(&:id); jobs = Delayed::Job.where("handler LIKE ?", "%UserGroupMailer%").reject { |j| keep.include?(Decidim::User.find_by(id: j.handler[%r{Decidim::User/(\d+)}, 1])&.decidim_organization_id) }; puts "kept for #{keep.inspect}, deleted #{jobs.size}"; jobs.each(&:destroy)') },
  # remove_deleted_users_left_data destroys versions the data migration already queued jobs for: they would retry for ~20 days.
  { id: 'c-prune-orphan-version-jobs', kind: :cmd, desc: 'Delete queued PaperTrail migration jobs whose version is gone (dry run first, see the script)', expect: /PRUNED: \d+/,
    cmd: %q(oc exec -i -c rails "$(pod)" -- env APPLY=1 bundle exec rails runner - < scripts/prune_orphan_version_jobs.rb) },
  { id: 'c-queued-jobs', kind: :cmd, desc: 'Queued jobs per queue',
    cmd: %q(rr 'pp Delayed::Job.where(failed_at: nil).group(:queue).count') },
  { id: 'c-2-up', kind: :manual, desc: 'Deployment repo: 2-up on main (delayed-job scaled to 10 to work off the queue), ArgoCD sync done (POINT OF NO RETURN)' },
  { id: 'c-cron-rows', kind: :cmd, desc: 'Cron rows recreated, no ComputeMetricsJob, DeleteInactiveAccountsJob scheduled', expect: /\A(?!.*ComputeMetricsJob)(?=.*DeleteInactiveAccountsJob).*SendNotificationMailDigestDailyJob/m,
    cmd: %(rr 'pp Delayed::Job.where.not(cron: nil).pluck(:cron, :handler).map { |c, h| [#{JOB_CLASS}, c] }') },
  # The first-night warnings (~3,360 mails, 3,100 from Dialog's SMTP) go out in batches instead of one burst; script header explains.
  { id: 'c-inactive-warnings-staggered', kind: :once, desc: 'First inactivity warnings queued with run_at spread (500 per 15 min), before the nightly job at 00:00', expect: /STAGGERED: \d+/,
    cmd: %q(oc exec -i -c rails "$(pod)" -- env APPLY=1 bundle exec rails runner - < scripts/stagger_inactive_warnings.rb) },
  # Rate per job class comes from Grafana (see the guide), not from a script: it needs the SSO session of a browser.
  { id: 'c-grafana-job-rates', kind: :manual, desc: 'Jobs worked off per job class and minute from Grafana (ruby_delayed_jobs_total, see the guide); record the rates and the PROD projection in the ticket' },

  # Cleanup after the deployment (phase D of the guide): undo everything that was only temporary.
  { id: 'd-queue-drained', kind: :cmd, desc: 'Queue worked off (the jobs queued by the migration and the tasks; jobs scheduled for later stay)', expect: /\A0\Z/,
    cmd: %q(rr 'p Delayed::Job.where(failed_at: nil, cron: nil).where("run_at <= ?", Time.current).count') },
  { id: 'd-inactive-warnings-sent', kind: :cmd, desc: 'All staggered inactivity warnings sent (0 queued): has to be 0 before 00:00, else the nightly job queues the rest twice', expect: /\A0\Z/,
    cmd: %q(rr 'p Delayed::Job.where(failed_at: nil).where("handler LIKE ?", "%ProcessInactiveParticipantJob%").count') },
  { id: 'd-failed-jobs', kind: :cmd, desc: 'Failed jobs since the deployment (look at them, none expected)',
    cmd: %q(rr 'pp Delayed::Job.where.not(failed_at: nil).group(:queue).count') },
  { id: 'd-allowlist-removed', kind: :cmd, desc: 'No IP allowlist left on the ingresses (public again)', expect: /\A\Z/,
    cmd: %q(oc get ingress -o jsonpath='{range .items[*]}{.metadata.annotations.haproxy\.router\.openshift\.io/ip_allowlist}{"\n"}{end}') },
  { id: 'd-3-cleanup', kind: :manual, desc: 'Deployment repo: 3-cleanup on main (Rack::Attack on again, delayed-job back to 1), ArgoCD sync done' },
  { id: 'd-rack-attack-on', kind: :cmd, desc: 'Rack::Attack is on again', expect: /\Atrue\Z/,
    cmd: %q(oc get deploy rails -o jsonpath='{.spec.template.spec.containers[?(@.name=="rails")].env[?(@.name=="ENABLE_RACK_ATTACK")].value}') },
  # Normal replicas: delayed-job and metrics-exporter 1; rails 1 on INT, 2 on PROD (overlay kustomization.yaml).
  { id: 'd-workers-normal', kind: :cmd, desc: 'rails, metrics-exporter and delayed-job back at their normal replicas',
    expect: ARGV[0] == 'prod' ? /\A2 1 1\Z/ : /\A1 1 1\Z/,
    cmd: %q(oc get deploy rails rails-metrics-exporter delayed-job -o jsonpath='{.items[*].spec.replicas}') }
].freeze

# Same helpers as the shell setup in upgrade_steps.html. Every `oc` in a step runs through the oc() function below, which sets
# --context and -n explicitly: the shell's current context or project is never read or changed (no `oc project`).
# The context is found by name (pitc-decidim-stlu-<env>/...); set OC_CONTEXT to use another one.
PRELUDE = <<~'SH'
  set -o pipefail
  ctx="${OC_CONTEXT:-$(command oc config get-contexts -o name | grep -m1 "^pitc-decidim-stlu-$ENV/")}"
  [ -n "$ctx" ] || { echo "no oc context for pitc-decidim-stlu-$ENV (oc login, or set OC_CONTEXT)" >&2; exit 1; }
  oc() { command oc --context "$ctx" -n "pitc-decidim-stlu-$ENV" "$@"; }
  oc whoami >/dev/null || exit 1
  pod() { oc get pods -l app=rails -o name | cut -d/ -f2 | head -n1; }
  # fetch <pod> <container> <remote file> <local file>: streams through `oc exec` are cut off now and then (exit 0, short file), so the
  # missing tail is requested again from the byte offset until size and sha256 equal those taken in the pod.
  fetch() { local pod=$1 ctr=$2 src=$3 dst=$4 want size have try
            want=$(oc exec "$pod" -c "$ctr" -- sha256sum "$src" | cut -d' ' -f1) && size=$(oc exec "$pod" -c "$ctr" -- stat -c %s "$src") || return 1
            : > "$dst"
            for try in $(seq 1 40); do
              have=$(stat -c %s "$dst"); [ "$have" -ge "$size" ] && break
              oc exec "$pod" -c "$ctr" -- tail -c +"$((have + 1))" "$src" >> "$dst" || true
            done
            [ "$(stat -c %s "$dst")" = "$size" ] && [ "$(sha256sum "$dst" | cut -d' ' -f1)" = "$want" ] || { echo "fetch of $src failed" >&2; return 1; }; }
  r()   { oc exec -c rails "$(pod)" -- bundle exec rails "$@"; }
  rr()  { r runner "$1"; }
  db()  { oc exec -i postgresql-0 -c postgresql -- bash -c "$1"; }
  bucket() { oc get secret ocp4-s3-storage -o jsonpath='{.data.bucket}' | base64 -d; }
  s3()  { local j; j=$(oc get secret ocp4-s3-storage -o json) || return 1
          docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -e AWS_DEFAULT_REGION=none -v "$PWD/dumps:/dumps" \
            -e AWS_ACCESS_KEY_ID="$(jq -r '.data["access-key-id"] | @base64d' <<<"$j")" \
            -e AWS_SECRET_ACCESS_KEY="$(jq -r '.data["secret-access-key"] | @base64d' <<<"$j")" \
            amazon/aws-cli --endpoint-url "$(jq -r '.data.endpoint | @base64d' <<<"$j")" s3 "$@"; }
SH

class Runbook
  # Commands use relative paths (dumps/, plans/), so always run from the repo root.
  Dir.chdir(File.expand_path('..', __dir__))

  def initialize(env)
    abort "unknown env #{env.inspect}, use int, prod or dev" unless %w[int prod dev].include?(env)
    @env = env
    @dir = File.expand_path("../tmp/runbook/#{env}", __dir__)
    @state_file = File.join(@dir, 'state.yml')
    FileUtils.mkdir_p(@dir)
    @state = File.exist?(@state_file) ? YAML.safe_load_file(@state_file) : new_state
  end

  def status
    STEPS.each do |step|
      s = steps[step[:id]] || {}
      extra = s['duration_s'] ? format('%6.1fs', s['duration_s']) : ''
      puts format('%-8s %-6s %-42s %s %s', s['status'] || 'pending', step[:kind], step[:id], extra, step[:desc])
    end
  end

  def run
    STEPS.each do |step|
      next if steps.dig(step[:id], 'status') == 'done'
      exit 1 unless execute(step)
    end
    puts "\nAll steps done for #{@env}."
  end

  def redo(id)
    step = STEPS.find { |s| s[:id] == id } or abort "unknown step #{id.inspect}, see `status`"
    if step[:kind] == :once && steps.dig(id, 'status') == 'done'
      print "#{id} is not idempotent and already ran. Type the step id to run it again: "
      abort 'aborted' unless $stdin.gets.to_s.strip == id
    end
    execute(step)
  end

  def reset
    FileUtils.mv(@state_file, File.join(@dir, "state-#{Time.now.strftime('%F-%H%M%S')}.yml")) if File.exist?(@state_file)
    @state = new_state
    save
    puts "Fresh #{@state_file}"
  end

  private

  def new_state = { 'env' => @env, 'created_at' => Time.now.iso8601, 'steps' => {} }
  def steps = @state['steps']
  def save = File.write(@state_file, @state.to_yaml)

  def execute(step)
    puts "\n== #{step[:id]}: #{step[:desc]}"
    record = { 'kind' => step[:kind].to_s, 'started_at' => Time.now.iso8601 }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    ok = step[:kind] == :manual ? confirm_manual : run_command(step, record)
    record.merge!('status' => ok ? 'done' : 'failed', 'finished_at' => Time.now.iso8601,
                  'duration_s' => (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(1))
    steps[step[:id]] = record
    save
    puts ok ? '   done' : "   FAILED, see #{record['log'] || 'above'}. Fix it, then `run` again."
    ok
  end

  def confirm_manual
    print '   Done? [y/N] '
    $stdin.gets.to_s.strip.casecmp?('y')
  end

  # Rails logger lines ("E, [time #pid] ERROR -- ...") reach stdout too, e.g. from the 0.29 code on INT/PROD before the upgrade.
  def without_log_lines(output)
    output.lines.grep_v(/\A[DIWEF], \[\d{4}-/).join.strip
  end

  def run_command(step, record)
    log = File.join(@dir, "#{step[:id]}.log")
    record['log'] = log
    record['command'] = step[:cmd]
    if ENV['RUNBOOK_DRY']
      puts "   [dry] #{step[:cmd]}"
      return true
    end

    output = +''
    status = nil
    File.open(log, 'w') do |f|
      f.puts "# #{Time.now.iso8601} #{step[:cmd]}"
      # `expect` only sees stdout; stderr (Rails deprecation warnings) is shown and logged, not matched.
      Open3.popen3({ 'ENV' => @env }, 'bash', '-c', "#{PRELUDE}\n#{step[:cmd]}") do |_stdin, out, err, wait|
        errs = Thread.new { err.each_line { |line| print "   #{line}"; f.write(line) } }
        out.each_line { |line| print "   #{line}"; f.write(line); output << line }
        errs.join
        status = wait.value
      end
    end
    record['exit'] = status.exitstatus
    return false unless status.success?
    return true unless step[:expect]

    matched = step[:expect].match?(without_log_lines(output))
    puts "   output does not match #{step[:expect].inspect}" unless matched
    matched
  end
end

USAGE = File.read(__FILE__, encoding: 'UTF-8')[/^#   scripts.*?(?=\n#\n)/m].gsub(/^# ?/, '')
env, command, arg = ARGV
abort USAGE unless %w[status run redo reset].include?(command)
runbook = Runbook.new(env.to_s)
case command
when 'status' then runbook.status
when 'run' then runbook.run
when 'redo' then exit(runbook.redo(arg.to_s) ? 0 : 1)
when 'reset' then runbook.reset
end
