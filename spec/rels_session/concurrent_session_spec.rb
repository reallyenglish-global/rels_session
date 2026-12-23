# frozen_string_literal: true

require "spec_helper"

RSpec.describe RelsSession::SessionStore, "concurrent writes" do
  let(:rex) { described_class.new(nil, concurrent_writes: true) }
  let(:turtle) { described_class.new(nil, concurrent_writes: true) }
  let(:sid) { rex.generate_sid }
  let(:identity) { "warden.user.user.key" }
  let(:bindings) { "login_token_lesson_bindings" }
  let(:user) { { identity => [[1], "synthetic"] } }
  let(:first) { ActionDispatch::Request.new({}) }
  let(:second) { ActionDispatch::Request.new({}) }

  def seed(data)
    rex.write_session(ActionDispatch::Request.new({}), sid, data, {})
  end

  def saved
    rex.find_session(ActionDispatch::Request.new({}), sid).last
  end

  it "resets the pool failure streak on a successful transactional write" do
    seed(user)
    data = rex.find_session(first, sid).last
    pool = RelsSession.redis
    allow(pool).to receive(:sleep)
    failure = lambda do
      expect { pool.with { raise RedisClient::CannotConnectError } }.to raise_error(RedisClient::CannotConnectError)
    end
    failure.call
    expect(rex.write_session(first, sid, data, {})).to eq(sid)
    failure.call
    expect(pool.ping).to eq("PONG")
  end

  it "keeps a first REX binding when an earlier Turtle sign-on commits last" do
    seed(user.merge("course_uuid" => "a"))
    delayed = turtle.find_session(first, sid).last
    grant = rex.find_session(second, sid).last
    grant[bindings] = { "ref" => "value" }
    rex.write_session(second, sid, grant, {})
    delayed.delete("course_uuid")
    delayed["course_id"] = 42
    expect(turtle.write_session(first, sid, delayed, {})).to eq(sid)
    expect(saved).to eq(user.merge(bindings => grant[bindings], "course_id" => 42))
  end

  it "does not restore a consumed carrier or overwrite a newer course" do
    seed(user.merge("trusted_launch" => { "version" => 1 }, "course_uuid" => "a"))
    delayed = rex.find_session(first, sid).last
    seed(user.merge("course_uuid" => "b"))
    delayed[bindings] = { "ref" => "value" }
    rex.write_session(first, sid, delayed, {})
    expect(saved).to eq(user.merge("course_uuid" => "b", bindings => delayed[bindings]))
  end

  it "rejects a binding-free stale write after logout" do
    seed(user)
    delayed = turtle.find_session(first, sid).last
    rex.delete_session(second, sid, {})
    expect(turtle.write_session(first, sid, delayed, {})).to be(false)
    expect(rex.peek_session(second, sid)).to be_nil
  end

  it "rejects a stale write even when the writer removed its map" do
    seed(user.merge(bindings => { "a" => "one" }))
    delayed = rex.find_session(first, sid).last
    delayed.delete(bindings)
    replacement = { identity => [[2], "other"] }
    seed(replacement)
    expect(rex.write_session(first, sid, delayed, {})).to be(false)
    expect(saved).to eq(replacement)
  end

  it "removes only observed references on a same-user clear" do
    seed(user.merge(bindings => { "a" => "one" }))
    delayed = rex.find_session(first, sid).last
    delayed.delete(bindings)
    seed(user.merge(bindings => { "a" => "one", "b" => "two" }))
    rex.write_session(first, sid, delayed, {})
    expect(saved.fetch(bindings)).to eq("b" => "two")
  end

  it "applies unopposed changes but preserves a newer value on collision" do
    seed(user.merge(bindings => { "a" => "one" }))
    delayed = rex.find_session(first, sid).last
    delayed[bindings].merge!("a" => "changed", "b" => "late")
    seed(user.merge(bindings => { "a" => "one", "b" => "winner" }))
    rex.write_session(first, sid, delayed, {})
    expect(saved.fetch(bindings)).to eq("a" => "changed", "b" => "winner")
  end

  it "merges concurrent additions without restoring removed references" do
    seed(user.merge(bindings => { "a" => "one" }))
    delayed = rex.find_session(first, sid).last
    delayed[bindings]["b"] = "two"
    seed(user.merge(bindings => { "c" => "three" }))
    rex.write_session(first, sid, delayed, {})
    expect(saved.fetch(bindings)).to eq("b" => "two", "c" => "three")
  end
end
