require 'rails_helper'

RSpec.describe Knowledge::PdfIngestion do
  it 'extracts text from a real PDF with the installed Poppler tools' do
    upload = StringIO.new(pdf_with_text('Safe PDF ingestion sample'), 'rb')

    expect(described_class.extract(upload)).to eq('Safe PDF ingestion sample')
  end

  it 'rejects a file without a PDF signature' do
    expect { described_class.extract(StringIO.new('not a pdf')) }
      .to raise_error(described_class::Error) { |error| expect(error.code).to eq('invalid_pdf') }
  end

  it 'rejects uploads larger than five megabytes while copying to the temporary file' do
    upload = StringIO.new("%PDF-1.4\n#{('x' * described_class::MAX_FILE_BYTES)}")

    expect { described_class.extract(upload) }
      .to raise_error(described_class::Error) { |error| expect(error.code).to eq('file_too_large') }
  end

  it 'rejects extracted text above the retrieval character limit' do
    stub_const('Knowledge::PdfIngestion::MAX_TEXT_CHARACTERS', 10)
    upload = StringIO.new(pdf_with_text('x' * 11), 'rb')

    expect { described_class.extract(upload) }
      .to raise_error(described_class::Error) { |error| expect(error.code).to eq('document_too_large') }
  end

  def pdf_with_text(text)
    lines = text.chars.each_slice(80).map do |characters|
      characters.join.gsub(/[\\()]/) { |character| "\\#{character}" }
    end
    text_commands = lines.map { |line| "(#{line}) Tj 0 -12 Td" }.join(' ')
    stream = "BT /F1 12 Tf 10 1900 Td #{text_commands} ET"
    objects = [
      '<< /Type /Catalog /Pages 2 0 R >>',
      '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
      '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 2000] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
      '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
      "<< /Length #{stream.bytesize} >>\nstream\n#{stream}\nendstream"
    ]
    build_pdf(objects)
  end

  def build_pdf(objects)
    pdf = "%PDF-1.4\n"
    offsets = [0]
    objects.each_with_index do |object, index|
      offsets << pdf.bytesize
      pdf << "#{index + 1} 0 obj\n#{object}\nendobj\n"
    end
    xref_offset = pdf.bytesize
    pdf << "xref\n0 #{offsets.length}\n0000000000 65535 f \n"
    offsets.drop(1).each { |offset| pdf << format('%010d 00000 n ', offset) << "\n" }
    pdf << "trailer\n<< /Size #{offsets.length} /Root 1 0 R >>\nstartxref\n#{xref_offset}\n%%EOF\n"
  end
end
