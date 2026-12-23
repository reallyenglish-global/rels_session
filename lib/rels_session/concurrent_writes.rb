# frozen_string_literal: true

module RelsSession
  # Opt in on every application sharing a learner cookie. Only a new or
  # rotated SID may be created; existing sessions commit against a live copy.
  module ConcurrentWrites
    SNAPSHOT = "rels_session.loaded"
    IDENTITY = "warden.user.user.key"
    BINDINGS = "login_token_lesson_bindings"
    class StaleSession < StandardError; end

    def find_session(request, session_id)
      id, data = super
      if id == session_id
        # The application can mutate nested values in place.
        request.set_header(SNAPSHOT, [id, RelsSession.serializer.dump(data)])
      end
      [id, data]
    end

    def write_session(request, session_id, session, options)
      id, snapshot = request.get_header(SNAPSHOT)
      return super unless id == session_id && snapshot && session

      before = RelsSession.serializer.load(snapshot)
      proposed = RelsSession.serializer.load(RelsSession.serializer.dump(session))
      commit_changes(store_keys(session_id), before, proposed)
      session_id
    rescue StaleSession
      false
    end

    private

    def commit_changes(keys, before, proposed)
      @redis.with do |redis|
        5.times do
          committed = redis.watch(*keys) do
            raw = redis.mget(*keys).compact.first
            raise StaleSession unless raw

            current = RelsSession.serializer.load(raw)
            payload = RelsSession.serializer.dump(reconcile(before, proposed, current))
            redis.multi do |transaction|
              keys.each { |key| transaction.set(key, payload, ex: @ttl) }
            end
          end
          return true if committed
        end
      end
      raise Error, "Concurrent session update failed"
    end

    def reconcile(before, proposed, current)
      raise StaleSession unless current[IDENTITY] == before[IDENTITY]
      return proposed if proposed[IDENTITY] != before[IDENTITY]
      raise StaleSession if before.key?(BINDINGS) && !current.key?(BINDINGS)

      merge_fields(before.except(BINDINGS), proposed.except(BINDINGS), current)
      merge_bindings(before, proposed, current)
      current
    end

    def merge_fields(before, proposed, current)
      # Apply only edits made by this request. A concurrent change to the
      # same field wins over a stale snapshot, including an explicit clear.
      (before.keys | proposed.keys).each do |key|
        next if before.slice(key) == proposed.slice(key)
        next unless current.slice(key) == before.slice(key)

        proposed.key?(key) ? current[key] = proposed[key] : current.delete(key)
      end
    end

    def merge_bindings(before, proposed, current)
      return unless before.key?(BINDINGS) || proposed.key?(BINDINGS)

      live = current.fetch(BINDINGS, {})
      merge_fields(before.fetch(BINDINGS, {}), proposed.fetch(BINDINGS, {}), live)
      if live.empty? && !proposed.key?(BINDINGS)
        current.delete(BINDINGS)
      else
        current[BINDINGS] = live.to_a.last(8).to_h
      end
    end
  end
end
