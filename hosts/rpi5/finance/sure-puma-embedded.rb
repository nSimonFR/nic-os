# Puma config for sure-web with Sidekiq embedded (nic.sidekiqEmbedded.sure).
# Loads Sure's own config/puma.rb, then starts Sidekiq in this process once Puma
# has booted. Sidekiq 8's configure_embed replays the configure_server blocks
# (Sure's redis/middleware/startup hooks, sidekiq-cron's schedule loader and
# launcher), so only what the CLI reads from config/sidekiq.yml is rebuilt here.
upstream = File.expand_path("config/puma.rb")
instance_eval(File.read(upstream), upstream, 1)

# Puma's own thread count; RAILS_MAX_THREADS stays the DB pool, which must cover
# Puma plus every Sidekiq thread.
puma_threads = Integer(ENV.fetch("PUMA_MAX_THREADS", 2))
threads puma_threads, puma_threads

raise_exception_on_sigterm false

sure_sidekiq = nil

after_booted do
  require "erb"
  require "yaml"
  yml = YAML.safe_load(ERB.new(File.read("config/sidekiq.yml")).result, symbolize_names: true)

  sure_sidekiq = Sidekiq.configure_embed do |config|
    config.queues = yml.fetch(:queues)
    config.concurrency = Integer(ENV.fetch("SIDEKIQ_EMBEDDED_CONCURRENCY", 1))
    yml.fetch(:capsules, {}).each do |name, cap|
      config.capsule(name.to_s) do |c|
        c.queues = cap.fetch(:queues)
        c.concurrency = Integer(cap.fetch(:concurrency))
      end
    end
  end
  sure_sidekiq.run
end

# A thread, as Dawarich does: stop takes mutexes, which a trap context refuses.
after_stopped { Thread.new { sure_sidekiq&.stop }.join }
