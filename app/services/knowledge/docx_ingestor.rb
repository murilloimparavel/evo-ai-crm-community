require 'nokogiri'
require 'zip'
require 'tempfile'

module Knowledge
  class DocxIngestor
    MAX_FILE_BYTES = 5.megabytes
    MAX_XML_BYTES = 2.megabytes
    MAX_TEXT_CHARACTERS = 4_000

    class Error < StandardError
      attr_reader :code, :status

      def initialize(code, status)
        super(code)
        @code = code
        @status = status
      end
    end

    def self.call(upload)
      new(upload).call
    end

    def initialize(upload)
      @upload = upload
    end

    def call
      raise Error.new('file_required', :unprocessable_entity) unless @upload.respond_to?(:read)
      raise Error.new('docx_required', :unprocessable_entity) unless File.extname(@upload.original_filename).casecmp?('.docx')
      raise Error.new('file_too_large', :payload_too_large) if @upload.size > MAX_FILE_BYTES

      with_tempfile do |path|
        xml = extract_xml(path)
        parse_text(xml)
      end
    rescue Errno::ENOENT
      raise Error.new('docx_parser_unavailable', :service_unavailable)
    end

    private

    def with_tempfile
      Tempfile.create(['knowledge-source', '.docx']) do |tempfile|
        tempfile.binmode
        @upload.rewind
        while (chunk = @upload.read(64.kilobytes))
          raise Error.new('file_too_large', :payload_too_large) if tempfile.size + chunk.bytesize > MAX_FILE_BYTES

          tempfile.write(chunk)
        end
        tempfile.flush
        yield tempfile.path
      end
    end

    def extract_xml(path)
      Zip::File.open(path) do |archive|
        entry = archive.find_entry('word/document.xml')
        raise Error.new('invalid_docx', :unprocessable_entity) unless entry
        raise Error.new('document_too_large', :payload_too_large) if entry.size > MAX_XML_BYTES

        xml = +''
        entry.get_input_stream do |stream|
          while (chunk = stream.read(64.kilobytes))
            raise Error.new('document_too_large', :payload_too_large) if xml.bytesize + chunk.bytesize > MAX_XML_BYTES

            xml << chunk
          end
        end
        raise Error.new('invalid_docx', :unprocessable_entity) if xml.empty?

        xml
      end
    rescue Zip::Error, Zlib::Error
      raise Error.new('invalid_docx', :unprocessable_entity)
    end

    def parse_text(xml)
      document = Nokogiri::XML(xml) { |config| config.strict.nonet }
      text = document.xpath('//*[local-name()="t"]').map(&:text).join(' ').gsub(/\s+/, ' ').strip
      raise Error.new('empty_document', :unprocessable_entity) if text.blank?
      raise Error.new('document_too_large', :payload_too_large) if text.length > MAX_TEXT_CHARACTERS

      text
    rescue Nokogiri::XML::SyntaxError
      raise Error.new('invalid_docx', :unprocessable_entity)
    end
  end
end
