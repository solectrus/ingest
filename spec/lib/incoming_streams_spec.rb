describe IncomingStreams do
  subject(:streams) { described_class.instance }

  let(:target) do
    Target.create!(influx_token: 'foo', bucket: 'test', org: 'test')
  end

  def processor
    Processor.new(influx_token: 'foo', bucket: 'test', org: 'test', precision: 'ns')
  end

  def scans
    count = 0
    subscriber =
      ActiveSupport::Notifications.subscribe('sql.active_record') do |*, payload|
        sql = payload[:sql]
        count += 1 if sql.include?('FROM "incomings"') && sql.include?('GROUP BY')
      end
    yield
    count
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  describe '#all' do
    before do
      target.incomings.create!(measurement: 'SENEC', field: 'a', value: 1, created_at: 2.minutes.ago)
      target.incomings.create!(measurement: 'SENEC', field: 'a', value: 2, created_at: 1.minute.ago)
      target.incomings.create!(measurement: 'SENEC', field: 'b', value: 3, created_at: 3.minutes.ago)
    end

    it 'counts the lines of each measurement and field' do
      expect(streams.all.transform_values { it[:count] })
        .to eq(%w[SENEC a] => 2, %w[SENEC b] => 1)
    end

    it 'reports the time of the newest line' do
      expect(streams.all[%w[SENEC a]][:last_at])
        .to eq(Incoming.where(field: 'a').maximum(:created_at))
    end

    it 'scans the table once' do
      expect(scans { 3.times { streams.all } }).to eq(1)
    end

    # A caller keeps the hash while the writer goes on.
    it 'returns a copy' do
      streams.all[%w[SENEC a]][:count] = 99

      expect(streams.all[%w[SENEC a]][:count]).to eq(2)
    end
  end

  # MAX(created_at) makes the scan read the table row of every line, because
  # `created_at` is not in the index. MAX(id) reads the rowid, which every
  # index holds: 369ms against 73ms on 800,000 lines.
  it 'reads the index alone' do
    sql = Incoming.group(:measurement, :field).select(Arel.sql(described_class::COLUMNS)).to_sql
    plan = ActiveRecord::Base.connection.select_all("EXPLAIN QUERY PLAN #{sql}")

    expect(plan.pluck('detail')).to all(include('COVERING INDEX'))
  end

  describe 'after the scan' do
    before do
      target.incomings.create!(measurement: 'SENEC', field: 'a', value: 1, created_at: 13.hours.ago)
      target.incomings.create!(measurement: 'SENEC', field: 'b', value: 1, created_at: 13.hours.ago)
      target.incomings.create!(measurement: 'SENEC', field: 'b', value: 1, created_at: 1.hour.ago)
      streams.load!
    end

    it 'counts what the writer stores, without a scan' do
      count = scans { processor.run(['SENEC a=1i', 'SENEC c=2i']) }

      expect(count).to be_zero
      expect(streams.all.transform_values { it[:count] })
        .to include(%w[SENEC a] => 2, %w[SENEC c] => 1)
    end

    it 'moves the time of the newest line' do
      processor.run(['SENEC a=1i'])

      expect(streams.all[%w[SENEC a]][:last_at])
        .to be_within(1).of(Time.current)
    end

    # The clock of Linux has nanoseconds, the table keeps microseconds.
    it 'keeps the time that the table stores' do
      allow(Time).to receive(:current).and_return(Time.at(Time.now.to_i, 123_456_789, :nsec))
      processor.run(['SENEC a=1i'])

      expect(streams.all[%w[SENEC a]][:last_at])
        .to eq(Incoming.where(field: 'a').maximum(:created_at))
    end

    it 'matches a fresh scan after a write and a cleanup' do
      processor.run(['SENEC a=1i', 'SENEC b=2i'])
      CleanupWorker.run
      counted = streams.all.transform_values { it[:count] }

      streams.reset!

      expect(counted).to eq(streams.all.transform_values { it[:count] })
    end

    # A collector that stopped keeps its stream until its last line expires.
    it 'drops a stream whose last line the cleanup deleted' do
      CleanupWorker.run

      expect(streams.all.keys).to eq([%w[SENEC b]])
    end

    # A rollback stores nothing, so it must count nothing.
    it 'counts nothing for a failed write' do
      allow(Outgoing).to receive(:insert_all!).and_raise(ActiveRecord::StatementInvalid)

      expect { processor.run(['SENEC a=1i']) }.to raise_error(ActiveRecord::StatementInvalid)
      expect(streams.all[%w[SENEC a]][:count]).to eq(1)
    end
  end

  # The scan finds these rows later. Counting them before would count them
  # twice.
  it 'ignores a write before the scan' do
    processor.run(['SENEC a=1i'])

    expect(streams.all[%w[SENEC a]][:count]).to eq(1)
  end

  it 'ignores a deletion before the scan' do
    target.incomings.create!(measurement: 'SENEC', field: 'a', value: 1)
    streams.subtract(%w[SENEC a] => 1)

    expect(streams.all[%w[SENEC a]][:count]).to eq(1)
  end
end
