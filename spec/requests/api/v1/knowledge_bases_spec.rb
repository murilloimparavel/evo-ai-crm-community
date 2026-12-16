require 'rails_helper'

RSpec.describe 'Knowledge bases API', type: :request do
  let(:user) { User.create!(name: 'Operator', email: "base-#{SecureRandom.hex(5)}@example.test") }

  before do
    actor = user
    allow_any_instance_of(Api::BaseController).to receive(:authenticate_request!) { Current.user = actor } # rubocop:disable RSpec/AnyInstance
    allow_any_instance_of(Api::BaseController).to receive(:has_user_permission?).and_return(true) # rubocop:disable RSpec/AnyInstance
  end

  after { Current.reset }

  it 'creates, lists and updates a base with optimistic locking' do
    post '/api/v1/knowledge_bases', params: { knowledge_base: { name: 'Vendas', description: 'Regras' } }, as: :json
    expect(response).to have_http_status(:created)
    id = response.parsed_body.dig('data', 'id')
    expect(KnowledgeBase.where(account_scope: 'community', name: 'Geral', legacy_default: true).count).to eq(1)
    get '/api/v1/knowledge_bases'
    expect(response.parsed_body['data'].pluck('id')).to include(id)
    patch "/api/v1/knowledge_bases/#{id}", params: { knowledge_base: { name: 'Equipe vendas', lock_version: 0 } }, as: :json
    expect(response).to have_http_status(:ok)
    patch "/api/v1/knowledge_bases/#{id}", params: { knowledge_base: { name: 'Sobrescrita', lock_version: 0 } }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(KnowledgeBase.find(id).name).to eq('Equipe vendas')
  end

  it 'does not expose another account or let service tokens manage bases' do
    foreign = KnowledgeBase.create!(name: 'Private', account_scope: 'other')
    get "/api/v1/knowledge_bases/#{foreign.id}"
    expect(response).to have_http_status(:not_found)
    get "/api/v1/knowledge_bases/#{foreign.id}/sources"
    expect(response).to have_http_status(:not_found)
    allow_any_instance_of(Api::BaseController).to receive(:authenticate_request!) do # rubocop:disable RSpec/AnyInstance
      Current.user = nil
      Current.service_authenticated = true
    end
    get '/api/v1/knowledge_bases'
    expect(response).to have_http_status(:forbidden)
  end

  it 'tests retrieval only inside the selected base and only for published entries' do
    target = KnowledgeBase.create!(account_scope: 'community', name: 'Alvo')
    other = KnowledgeBase.create!(account_scope: 'community', name: 'Outra')
    KnowledgeEntry.create!(account_scope: 'community', knowledge_base: target, title: 'Piscina visível', body: 'Piscina quente',
                           content_type: 'rule', status: 'published')
    KnowledgeEntry.create!(account_scope: 'community', knowledge_base: target, title: 'Piscina rascunho', body: 'Piscina fria', content_type: 'rule',
                           status: 'draft')
    KnowledgeEntry.create!(account_scope: 'community', knowledge_base: other, title: 'Piscina alheia', body: 'Piscina limpa', content_type: 'rule',
                           status: 'published')
    post "/api/v1/knowledge_bases/#{target.id}/test_retrieval", params: { query: 'piscina' }, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['data'].pluck('title')).to eq(['Piscina visível'])
  end

  # rubocop:disable RSpec/ExampleLength, RSpec/MultipleExpectations
  it 'ingests a DOCX into one scoped draft and deduplicates a repeated upload' do
    require 'tempfile'
    base = KnowledgeBase.create!(account_scope: 'community', name: 'Procedimentos')
    Tempfile.create(['source', '.docx']) do |archive|
      archive_path = archive.path
      archive.close
      Zip::OutputStream.open(archive_path) do |zip_file|
        zip_file.put_next_entry('word/document.xml')
        zip_file.write('<w:document xmlns:w="urn:w"><w:p><w:r><w:t>Texto de teste</w:t></w:r></w:p></w:document>')
      end
      2.times do |index|
        upload_docx(base, archive_path)
        expect(response).to have_http_status(index.zero? ? :created : :ok)
        expect(response.parsed_body.dig('data', 'title')).to start_with('source')
        expect(response.parsed_body.dig('data', 'status')).to eq('draft')
        expect(response.parsed_body.dig('data', 'body')).to be_nil
      end
      expect(KnowledgeEntry.where(account_scope: 'community', knowledge_base: base).count).to eq(1)
      get "/api/v1/knowledge_bases/#{base.id}/sources", params: { per_page: 500 }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig('meta', 'per_page')).to eq(100)
      source = response.parsed_body.fetch('data').sole
      expect(source.fetch('name')).to start_with('source')
      expect(source.slice('status', 'source_type')).to eq('status' => 'draft', 'source_type' => 'docx')
      entry_id = source.fetch('id')
      patch "/api/v1/knowledge_entries/#{entry_id}", params: { ai_knowledge_entry: { source: 'manual reference' } }, as: :json
      expect(response).to have_http_status(:ok)
      upload_docx(base, archive_path)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig('data', 'id')).to eq(entry_id)
      get "/api/v1/knowledge_bases/#{base.id}/sources"
      expect(response.parsed_body.dig('data', 0, 'name')).to start_with('source')
      get "/api/v1/knowledge_entries/#{entry_id}"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig('data', 'body')).to eq('Texto de teste')
    end
  end
  # rubocop:enable RSpec/ExampleLength, RSpec/MultipleExpectations

  it 'rejects DOCX ingestion from another account and into an archived base' do
    foreign = KnowledgeBase.create!(account_scope: 'other', name: 'Private')
    post "/api/v1/knowledge_bases/#{foreign.id}/ingest_source", params: { file: 'ignored' }
    expect(response).to have_http_status(:not_found)
    archived = KnowledgeBase.create!(account_scope: 'community', name: 'Archived', status: 'archived')
    post "/api/v1/knowledge_bases/#{archived.id}/ingest_source", params: { file: 'ignored' }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body['error']).to eq('base_archived')
  end

  it 'dispatches PDF uploads to the PDF extractor and returns deduplicated metadata' do
    base = KnowledgeBase.create!(account_scope: 'community', name: 'Policies')
    allow(Knowledge::PdfIngestion).to receive(:extract).and_return('PDF policy text')
    Tempfile.create(['policy', '.pdf']) do |file|
      file.write('%PDF-test')
      file.flush
      2.times do |index|
        upload = Rack::Test::UploadedFile.new(file.path, 'application/pdf')
        post "/api/v1/knowledge_bases/#{base.id}/ingest_source", params: { file: upload }
        expect(response).to have_http_status(index.zero? ? :created : :ok)
        expect(response.parsed_body.dig('data', 'source')).to start_with('policy')
        expect(response.parsed_body.dig('data', 'status')).to eq('draft')
        expect(response.parsed_body.dig('data', 'body')).to be_nil
      end
    end
    expect(KnowledgeEntry.where(account_scope: 'community', knowledge_base: base).count).to eq(1)
    get "/api/v1/knowledge_bases/#{base.id}/sources"
    expect(response.parsed_body.dig('data', 0, 'source_type')).to eq('pdf')
  end

  it 'enforces complete import metadata with a database check constraint' do
    base = KnowledgeBase.create!(account_scope: 'community', name: 'Metadata')
    entry = KnowledgeEntry.create!(account_scope: 'community', knowledge_base: base, title: 'Imported', body: 'Content', content_type: 'company',
                                   ingestion_type: 'pdf', ingestion_name: 'guide.pdf', ingestion_digest: 'a' * 64)
    invalid_row = entry.attributes.except('id', 'created_at', 'updated_at').merge('ingestion_digest' => nil)

    expect do
      KnowledgeEntry.insert_all!([invalid_row]) # rubocop:disable Rails/SkipsModelValidations
    end.to raise_error(ActiveRecord::StatementInvalid, /knowledge_entries_ingestion_metadata_complete/)
  end

  it 'enforces import identity uniqueness in the database per base' do
    base = KnowledgeBase.create!(account_scope: 'community', name: 'Identity')
    entry = KnowledgeEntry.create!(account_scope: 'community', knowledge_base: base, title: 'Imported', body: 'Content', content_type: 'company',
                                   ingestion_type: 'docx', ingestion_name: 'guide.docx', ingestion_digest: 'b' * 64)
    duplicate_row = entry.attributes.except('id', 'created_at', 'updated_at').merge('source' => 'renamed.docx')

    expect do
      KnowledgeEntry.insert_all!([duplicate_row]) # rubocop:disable Rails/SkipsModelValidations
    end.to raise_error(ActiveRecord::RecordNotUnique, /index_knowledge_entries_on_ingestion_identity/)
  end

  def upload_docx(base, archive_path)
    upload = Rack::Test::UploadedFile.new(archive_path, 'application/vnd.openxmlformats-officedocument.wordprocessingml.document')
    post "/api/v1/knowledge_bases/#{base.id}/ingest_source", params: { file: upload }
  end

  it 'publishes entries in an active non-default base for administrators' do
    target = KnowledgeBase.create!(account_scope: 'community', name: 'Restrita')
    entry = KnowledgeEntry.create!(account_scope: 'community', knowledge_base: target, title: 'Regra', body: 'Texto', content_type: 'rule',
                                   status: 'draft')
    allow_any_instance_of(User).to receive(:administrator?).and_return(true) # rubocop:disable RSpec/AnyInstance
    post "/api/v1/knowledge_entries/#{entry.id}/publish"
    expect(response).to have_http_status(:ok)
    expect(entry.reload.status).to eq('published')
  end

  it 'allows an administrator to move and publish a draft to an active base' do
    general = KnowledgeBase.create!(account_scope: 'community', name: 'Geral', legacy_default: true)
    restricted = KnowledgeBase.create!(account_scope: 'community', name: 'Restrita')
    entry = KnowledgeEntry.create!(account_scope: 'community', knowledge_base: general, title: 'Rule', body: 'Text', content_type: 'rule',
                                   status: 'draft', created_by_id: user.id)
    allow_any_instance_of(User).to receive(:administrator?).and_return(true) # rubocop:disable RSpec/AnyInstance
    patch "/api/v1/knowledge_entries/#{entry.id}", params: { ai_knowledge_entry: { knowledge_base_id: restricted.id, status: 'published' } },
                                                   as: :json
    expect(response).to have_http_status(:ok)
    expect(entry.reload.attributes.slice('knowledge_base_id', 'status')).to eq('knowledge_base_id' => restricted.id, 'status' => 'published')
  end

  it 'requires publish permission for status changes through update' do
    general = KnowledgeBase.create!(account_scope: 'community', name: 'Geral', legacy_default: true)
    entry = KnowledgeEntry.create!(account_scope: 'community', knowledge_base: general, title: 'Rule', body: 'Text', content_type: 'rule',
                                   status: 'draft', created_by_id: user.id)
    allow_any_instance_of(User).to receive(:administrator?).and_return(true) # rubocop:disable RSpec/AnyInstance
    allow_any_instance_of(Api::BaseController).to receive(:has_user_permission?) do |_, _, permission| # rubocop:disable RSpec/AnyInstance
      permission != 'ai_knowledge.publish'
    end
    patch "/api/v1/knowledge_entries/#{entry.id}", params: { ai_knowledge_entry: { status: 'published' } }, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(entry.reload.status).to eq('draft')
  end

  it 'requires publish permission to move an already published entry to another base' do
    source = KnowledgeBase.create!(account_scope: 'community', name: 'Origem')
    target = KnowledgeBase.create!(account_scope: 'community', name: 'Destino')
    entry = KnowledgeEntry.create!(account_scope: 'community', knowledge_base: source, title: 'Rule', body: 'Text', content_type: 'rule',
                                   status: 'published', created_by_id: user.id)
    allow_any_instance_of(User).to receive(:administrator?).and_return(true) # rubocop:disable RSpec/AnyInstance
    allow_any_instance_of(Api::BaseController).to receive(:has_user_permission?) do |_, _, permission| # rubocop:disable RSpec/AnyInstance
      permission != 'ai_knowledge.publish'
    end
    patch "/api/v1/knowledge_entries/#{entry.id}", params: { ai_knowledge_entry: { knowledge_base_id: target.id } }, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(entry.reload.knowledge_base_id).to eq(source.id)
    patch "/api/v1/knowledge_entries/#{entry.id}", params: { knowledge_entry: { body: 'Changed live rule' } }, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(entry.reload.body).to eq('Text')
  end

  it 'creates and reuses the default base for legacy article creation' do
    2.times do |index|
      post '/api/v1/knowledge_entries', params: { ai_knowledge_entry: { title: "Rule #{index}", body: 'Text', content_type: 'rule' } }, as: :json
      expect(response).to have_http_status(:created)
    end
    expect(KnowledgeBase.where(account_scope: 'community', legacy_default: true).count).to eq(1)
    expect(KnowledgeEntry.where(account_scope: 'community').pluck(:knowledge_base_id).uniq).to eq([KnowledgeBase.find_by!(account_scope: 'community',
                                                                                                                          legacy_default: true).id])
  end
end
