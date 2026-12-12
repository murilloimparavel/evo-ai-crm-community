require 'open3'
require 'tempfile'
require 'timeout'

module Knowledge
  class PdfIngestion
    MAX_FILE_BYTES = 5.megabytes
    MAX_TEXT_CHARACTERS = 4_000
    MAX_OUTPUT_BYTES = MAX_TEXT_CHARACTERS * 4
    MAX_PAGES = 100
    TIMEOUT_SECONDS = 20

    class Error < StandardError
      attr_reader :code, :status

      def initialize(code, status)
        @code = code
        @status = status
        super(code)
      end
    end

    def self.extract(upload)
      new.extract(upload)
    end

    def extract(upload)
      @deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + TIMEOUT_SECONDS
      with_pdf(upload) do |path|
        pages = page_count(path)
        raise Error.new('document_too_large', :payload_too_large) if pages > MAX_PAGES

        text = extract_text(path)
        text = text.force_encoding(Encoding::UTF_8)
        raise Error.new('invalid_pdf', :unprocessable_entity) unless text.valid_encoding?

        text = text.gsub(/\s+/, ' ').strip
        raise Error.new('empty_document', :unprocessable_entity) if text.blank?
        raise Error.new('document_too_large', :payload_too_large) if text.length > MAX_TEXT_CHARACTERS

        text
      end
    end

    private

    def with_pdf(upload)
      tempfile = Tempfile.new(['knowledge-source-', '.pdf'])
      tempfile.binmode
      upload.rewind
      copy_pdf!(upload, tempfile)
      tempfile.flush
      yield tempfile.path
    rescue Errno::ENOENT
      raise Error.new('pdf_parser_unavailable', :service_unavailable)
    ensure
      tempfile&.close!
      upload.rewind if upload.respond_to?(:rewind)
      @deadline = nil
    end

    def copy_pdf!(upload, tempfile)
      header = +''
      total = 0
      while (chunk = upload.read(64.kilobytes))
        total += chunk.bytesize
        raise Error.new('file_too_large', :payload_too_large) if total > MAX_FILE_BYTES

        header << chunk if header.bytesize < 5
        tempfile.write(chunk)
      end
      raise Error.new('invalid_pdf', :unprocessable_entity) unless header.start_with?('%PDF-')
      raise Error.new('invalid_pdf', :unprocessable_entity) if total.zero?
    end

    def page_count(path)
      output, _error, status = run_command('pdfinfo', path, limit: 16.kilobytes)
      raise Error.new('invalid_pdf', :unprocessable_entity) unless status.success?

      pages = output[/^Pages:\s+(\d+)\s*$/, 1]
      raise Error.new('invalid_pdf', :unprocessable_entity) unless pages

      pages.to_i
    end

    def extract_text(path)
      output, _error, status = run_command('pdftotext', '-layout', '-enc', 'UTF-8', '-f', '1', '-l', MAX_PAGES.to_s, path, '-',
                                           limit: MAX_OUTPUT_BYTES)
      raise Error.new('invalid_pdf', :unprocessable_entity) unless status.success?

      output
    end

    def run_command(*command, limit:)
      output = +''
      error = +''
      status = Open3.popen3(*command, pgroup: true) do |stdin, stdout, stderr, wait_thread|
        stdin.close
        stdout.binmode
        stderr.binmode
        error_reader = read_errors(stderr, error)
        collect_output(stdout, wait_thread, error_reader, output, limit)
      end

      [output, error, status]
    rescue Errno::ENOENT
      raise Error.new('pdf_parser_unavailable', :service_unavailable)
    end

    def read_errors(stderr, error)
      Thread.new do
        loop do
          chunk = stderr.readpartial(4.kilobytes)
          error << chunk.byteslice(0, 4.kilobytes - error.bytesize) if error.bytesize < 4.kilobytes
        end
      rescue IOError
        nil
      end
    end

    def collect_output(stdout, wait_thread, error_reader, output, limit)
      timeout = @deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise Error.new('pdf_processing_timeout', :unprocessable_entity) unless timeout.positive?

      status = Timeout.timeout(timeout) do
        read_output!(stdout, output, limit)
        wait_thread.value
      end
      error_reader.value
      status
    rescue Timeout::Error
      raise Error.new('pdf_processing_timeout', :unprocessable_entity)
    ensure
      stop_process(wait_thread)
      error_reader.kill if error_reader.alive?
    end

    def read_output!(stdout, output, limit)
      loop do
        chunk = stdout.readpartial(8.kilobytes)
        raise Error.new('document_too_large', :payload_too_large) if output.bytesize + chunk.bytesize > limit

        output << chunk
      rescue EOFError
        break
      end
    end

    def stop_process(wait_thread)
      return unless wait_thread.alive?

      kill_process_group('TERM', wait_thread.pid)
      return if wait_thread.join(0.2)

      kill_process_group('KILL', wait_thread.pid)
      wait_thread.join
    end

    def kill_process_group(signal, pid)
      Process.kill(signal, -pid)
    rescue Errno::ESRCH
      nil
    end
  end
end
