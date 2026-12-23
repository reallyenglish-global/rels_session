# frozen_string_literal: true

# Redis connection pool with bounded retries and a short circuit breaker.
class RedisPool
  FAILURE_THRESHOLD = 2
  MAX_RETRIES = 3
  BACKOFF_BASE = 0.5 # seconds
  BACKOFF_MAX = 5 # seconds

  def initialize(pool_options, redis_options)
    @pool = ConnectionPool.new(**pool_options) do
      ::Redis.new(redis_options)
    end
    @state_lock = Mutex.new
    @failure_count = 0
    @last_failure_at = nil
  end

  def with
    raise circuit_open_error if circuit_open?

    result = @pool.with { |redis| retry_connection(redis) { yield redis } }
    @state_lock.synchronize { @failure_count = 0 }
    result
  rescue RedisClient::FailoverError, RedisClient::CannotConnectError
    record_failure
    raise
  end

  private

  def retry_connection(redis)
    retries = 0
    begin
      yield
    rescue RedisClient::FailoverError, RedisClient::CannotConnectError => e
      raise if retries >= MAX_RETRIES

      retries += 1
      warn "[RedisPool] Redis connection lost: #{e.class} #{e.message}. Reconnecting (attempt #{retries})..."
      sleep jitter_backoff(retries)
      reconnect(redis)
      retry
    end
  end

  def reconnect(redis)
    redis.close # Properly close the broken connection
    # No need to create new object — ConnectionPool will reinitialize next checkout
  end

  def jitter_backoff(retries)
    base = [BACKOFF_BASE * (2**(retries - 1)), BACKOFF_MAX].min
    rand(base..(base + BACKOFF_BASE))
  end

  def record_failure
    @state_lock.synchronize do
      @failure_count += 1
      @last_failure_at = monotonic_now
    end
  end

  def circuit_open?
    @state_lock.synchronize do
      @failure_count >= FAILURE_THRESHOLD && (monotonic_now - @last_failure_at) < BACKOFF_MAX
    end
  end

  def monotonic_now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def circuit_open_error
    RuntimeError.new("RedisPool circuit open after repeated failures")
  end

  def method_missing(method, *args, **kwargs, &block)
    with do |redis|
      redis.public_send(method, *args, **kwargs, &block)
    end
  end

  def respond_to_missing?(method_name, include_private = false)
    ::Redis.instance_methods.include?(method_name) || super
  end
end
