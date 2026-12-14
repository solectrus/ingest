require 'singleton'

# What the buffer holds, per measurement and field: how many lines, and when
# the last one arrived. The statistics page needs both, for the total, for the
# sensor list and for the measurement cards.
#
# A scan of the whole index answers the same question, but it grows with the
# buffer: about 170 ms on a buffer of 1.7 million lines, and seconds when the
# index is not in the cache of the operating system. A page that scans on
# every request pays that each time. This class scans once and then counts
# along with the writer and the cleanup, so the page reads a hash.
#
# The counts cover the whole buffer and not a time window. A collector that
# stopped thus keeps its stream, with the age of its last line, until the
# cleanup deletes that line. The page exists to show exactly that.
#
# The scan runs once, at boot (config.ru), or at the first read without it.
# Every change of the table after it must go through #add or #subtract, and
# both run under the write lock of the database, like the scan. A write thus
# lands either in the scan or in a count, never in both and never in neither.
class IncomingStreams
  include Singleton

  # It asks for MAX(id) and not for MAX(created_at), and the difference is
  # large. SQLite holds the rowid in every index, and `id` is the rowid, so
  # the scan reads the index alone. `created_at` is not in the index, and the
  # scan then reads the table row of every line: 369ms against 73ms on a
  # buffer of 800,000 lines. The ids go to a second query, which reads about
  # 60 rows by primary key.
  #
  # The buffer grows in order, so the highest id of a group carries its newest
  # time.
  COLUMNS = <<~SQL.squish
    measurement,
    field,
    COUNT(*) AS count,
    MAX(id) AS id
  SQL

  def initialize
    @mutex = Mutex.new
    @streams = nil
  end

  # { [measurement, field] => { count:, last_at: } }, a copy that the caller
  # may keep while the writer goes on.
  def all
    load! unless @streams

    @mutex.synchronize { @streams.transform_values(&:dup) }
  end

  # The scan holds the write lock, so no line arrives and no cleanup deletes
  # while it counts. A page that asks while the boot still scans waits for that
  # scan and does not run its own.
  def load!
    Database.thread_safe_write { @streams ||= scan } # rubocop:disable Naming/MemoizedInstanceVariableName
  end

  # Rows that the writer stored, each with :measurement, :field and
  # :created_at. The caller holds the write lock and calls after the commit: a
  # rollback stores nothing, so it must count nothing.
  #
  # The writer gives each row the time of its batch, and the lock keeps the
  # batches in order, so each row carries the newest time of its stream.
  #
  # The time is cut to the microseconds that the table keeps. On Linux the
  # clock has nanoseconds, and the page compares this time with
  # MIN(created_at) of the table. A buffer of one batch then shows a range of
  # a few hundred nanoseconds instead of none, and a throughput of millions.
  #
  # Before the first scan there is nothing to count into. The scan then finds
  # these rows in the table.
  def add(rows)
    @mutex.synchronize do
      next unless @streams

      rows.each do |row|
        entry = @streams[[row[:measurement], row[:field]]] ||= { count: 0 }
        entry[:count] += 1
        entry[:last_at] = row[:created_at].floor(6)
      end
    end
  end

  # What the cleanup deleted, as { [measurement, field] => count }. The
  # cleanup deletes the oldest lines, so the newest line of a stream stays
  # until the stream has no line left, and the stream then goes away.
  def subtract(counts)
    @mutex.synchronize do
      next unless @streams

      counts.each do |key, count|
        entry = @streams[key] or next
        entry[:count] -= count
        @streams.delete(key) unless entry[:count].positive?
      end
    end
  end

  # Forgets the counts. The next read scans the table again.
  def reset!
    @streams = nil
  end

  private

  def scan
    rows = Incoming.group(:measurement, :field).pluck(Arel.sql(COLUMNS))
    times = Incoming.where(id: rows.map(&:last)).pluck(:id, :created_at).to_h

    rows.to_h do |measurement, field, count, id|
      [[measurement, field], { count:, last_at: times[id] }]
    end
  end
end
