# frozen_string_literal: true

RSpec.describe RelsSession::UserSessions do
  let(:user) { double(uuid: SecureRandom.uuid) }

  let(:instance) { described_class.new(user.uuid) }
  let(:instance_with_options) { described_class.new(user.uuid, expires_after: 45) }
  let(:session_id) { SecureRandom.hex }

  describe "#initialize" do
    it "sets the ttl" do
      expect(instance_with_options.instance_variable_get(:@ttl)).to eq(45)
    end
  end

  describe "#add" do
    subject(:add) { instance.add(session_id.dup) }

    it "adds the session to the list" do
      expect { add }.to change(instance, :list)
        .from([])
        .to([session_id])

      expect { add }.not_to change(instance, :list)
    end
  end

  describe "#remove" do
    subject(:remove) { instance.remove(session_id) }

    before do
      instance.add(session_id.dup)
    end

    it "removes the session" do
      expect { remove }.to change(instance, :list)
        .from([session_id])
        .to([])

      expect { remove }.not_to change(instance, :list)
    end

    context "with multiple session ids" do
      let(:session_id) { [SecureRandom.hex, SecureRandom.hex] }

      before do
        instance.add(session_id.dup << SecureRandom.hex)
      end

      it "removes multiple sessions" do
        expect { remove }.to change { instance.list.size }
          .from(3)
          .to(1)
        expect { remove }.not_to change(instance, :list)
      end
    end
  end

  describe "#remove_all" do
    let(:session_ids) { [SecureRandom.hex, SecureRandom.hex] }

    before do
      session_ids.each { |id| instance.add(id.dup) }
    end

    it "removes members in one command and counts only actual removals" do
      instance.add("keep")
      ids = session_ids + [session_ids.first, "missing"]
      key = "#{RelsSession.namespace}:user_sessions:#{user.uuid}"

      RelsSession.redis.with do |redis|
        expect(redis).to receive(:srem).with(key, ids).once.and_call_original
        expect(instance.remove_all(ids + [nil])).to eq(2)
      end

      expect(instance.list).to eq(["keep"])
      expect(RelsSession.stats.totals[:total_sessions]).to eq(1)
    end

    it "ignores empty batches" do
      expect(instance.remove_all([nil])).to be_nil
      expect(instance.list).to match_array(session_ids)
    end
  end

  describe ".list" do
    it "yields sessions when streaming" do
      key = [RelsSession.namespace, "user_sessions", user.uuid].join(":")
      sessions = []
      allow(RelsSession.redis).to receive(:then).and_yield(instance_double("Redis", scan: ["0", [key]], flushall: nil))
      described_class.list(stream: true) { |value| sessions << value }
      expect(sessions).to eq([key])
    end
  end
end
