describe CleanupWorker do
  let!(:old_entry) do
    target.incomings.create!(
      measurement: 'SENEC',
      field: 'test',
      value: 42,
      created_at: 13.hours.ago, # Older than 12 hours (default)
    )
  end

  let!(:recent_entry) do
    target.incomings.create!(
      measurement: 'SENEC',
      field: 'test',
      value: 42,
      created_at: 5.hours.ago, # Within the 12-hour retention period (default)
    )
  end

  let(:target) do
    Target.create!(influx_token: 'foo', bucket: 'test', org: 'test')
  end

  describe '.run' do
    context 'when the database works' do
      before { described_class.run }

      it 'deletes old entries' do
        expect(Incoming.exists?(old_entry.id)).to be false
      end

      it 'does not delete recent entries' do
        expect(Incoming.exists?(recent_entry.id)).to be true
      end
    end

    context 'when the database fails' do
      before do
        allow(Database).to receive(:thread_safe_write).and_raise(
          ActiveRecord::StatementInvalid,
          'database is locked',
        )
      end

      it 'reports the error and does not raise' do
        expect { described_class.run }.not_to raise_error
      end

      it 'keeps the entries' do
        expect { described_class.run }.not_to change(Incoming, :count)
      end
    end
  end

  # Without the hint SQLite walks the index of measurement and field and reads
  # the table row of every line in the buffer, while the writers wait.
  describe '.expired_streams' do
    it 'reads the expired lines by their time' do
      sql = nil
      subscriber =
        ActiveSupport::Notifications.subscribe('sql.active_record') do |*, payload|
          sql = payload[:sql] if payload[:sql].include?('GROUP BY')
        end
      described_class.expired_streams(Incoming.where(created_at: ..CleanupWorker::RETENTION.ago))
      ActiveSupport::Notifications.unsubscribe(subscriber)

      plan = ActiveRecord::Base.connection.select_all("EXPLAIN QUERY PLAN #{sql}")

      expect(plan.pluck('detail').first).to include('USING INDEX index_incomings_on_created_at')
    end

    it 'counts the expired lines per measurement and field' do
      expired = Incoming.where(created_at: ..CleanupWorker::RETENTION.ago)

      expect(described_class.expired_streams(expired)).to eq(%w[SENEC test] => 1)
    end
  end

  describe '.run_loop' do
    before { allow(Process).to receive(:warmup) }

    it 'calls .run repeatedly and sleeps in between' do
      allow(described_class).to receive(:sleep) # Stub sleep to avoid waiting

      call_count = 0
      allow(described_class).to receive(:run) do
        call_count += 1
        raise 'STOP' if call_count >= 3
      end

      expect do
        described_class.run_loop
      rescue StandardError => e
        raise unless e.message == 'STOP'
      end.not_to raise_error

      expect(described_class).to have_received(:run).at_least(3).times
    end

    it 'runs before it sleeps, so a restart does not delay the cleanup' do
      order = []
      allow(described_class).to receive(:sleep) { order << :sleep }
      allow(described_class).to receive(:run) do
        order << :run
        raise 'STOP' if order.count(:run) >= 2
      end

      begin
        described_class.run_loop
      rescue StandardError => e
        raise unless e.message == 'STOP'
      end

      expect(order.first).to eq(:run)
    end

    it 'releases memory after each cleanup, before it sleeps' do
      order = []
      allow(Process).to receive(:warmup) { order << :warmup }
      allow(described_class).to receive(:sleep) { order << :sleep }
      allow(described_class).to receive(:run) do
        order << :run
        raise 'STOP' if order.count(:run) >= 3
      end

      begin
        described_class.run_loop
      rescue StandardError => e
        raise unless e.message == 'STOP'
      end

      expect(order).to eq(%i[run warmup sleep run warmup sleep run])
    end
  end

  describe '.release_memory' do
    it 'frees the empty heap pages' do
      allow(Process).to receive(:warmup)

      described_class.release_memory

      expect(Process).to have_received(:warmup)
    end
  end
end
