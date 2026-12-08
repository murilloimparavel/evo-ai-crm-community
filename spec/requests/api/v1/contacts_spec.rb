# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'POST /api/v1/contacts', type: :request do
  let(:service_token) { 'spec-service-token' }
  let(:headers) do
    {
      'X-Service-Token' => service_token
    }
  end

  before do
    ENV['EVOAI_CRM_API_TOKEN'] = service_token
  end

  after do
    ENV.delete('EVOAI_CRM_API_TOKEN')
    Current.reset
  end

  def json_response
    JSON.parse(response.body)
  end

  it 'creates contact with one label and persists it' do
    post '/api/v1/contacts',
         params: { name: 'John One', email: 'john-one@example.com', labels: ['vip'] },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:created)
    created_contact = Contact.find_by(email: 'john-one@example.com')
    expect(created_contact).to be_present
    expect(created_contact.label_list).to eq(['vip'])
  end

  it 'creates contact with multiple labels and persists them normalized' do
    post '/api/v1/contacts',
         params: { name: 'John Multi', email: 'john-multi@example.com', labels: [' vip ', 'sales'] },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:created)
    created_contact = Contact.find_by(email: 'john-multi@example.com')
    expect(created_contact).to be_present
    expect(created_contact.label_list).to match_array(%w[vip sales])
  end

  it 'creates contact without labels preserving existing behavior' do
    post '/api/v1/contacts',
         params: { name: 'John Plain', email: 'john-plain@example.com' },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:created)
    created_contact = Contact.find_by(email: 'john-plain@example.com')
    expect(created_contact).to be_present
    expect(created_contact.label_list).to eq([])
  end

  it 'returns controlled 4xx for malformed labels payload' do
    post '/api/v1/contacts',
         params: { name: 'Invalid Labels', email: 'invalid-labels@example.com', labels: 'vip' },
         headers: headers,
         as: :json

    expect(response).to have_http_status(:unprocessable_content)
    expect(json_response.dig('error', 'code')).to eq('INVALID_PARAMETER')
  end

  it 'identifies existing contacts for distinct duplicate fields' do
    email_contact = Contact.create!(name: 'Email contact', email: 'existing@example.com')
    phone_contact = Contact.create!(name: 'Phone contact', phone_number: '+5511998765432')

    post '/api/v1/contacts', params: { name: 'New', email: 'EXISTING@example.com', phone_number: '+5511998765432' }, headers: headers, as: :json

    expect(response).to have_http_status(:unprocessable_entity)
    expect(json_response.dig('error', 'code')).to eq('RESOURCE_ALREADY_EXISTS')
    expect(json_response.dig('error', 'details', 'contacts')).to include(
      hash_including('id' => email_contact.id, 'field' => 'email'),
      hash_including('id' => phone_contact.id, 'field' => 'phone_number')
    )
  end

  it 'finds a legacy phone variant and does not create another contact' do
    existing = Contact.create!(name: 'Legacy phone', phone_number: '+557499879409')
    Contact.where(id: existing.id).update_all(phone_number: '+5574999879409') # rubocop:disable Rails/SkipsModelValidations

    expect do
      post '/api/v1/contacts', params: { name: 'New', phone_number: '+557499879409' }, headers: headers, as: :json
    end.not_to change(Contact, :count)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(json_response.dig('error', 'details', 'contacts')).to include(hash_including('id' => existing.id, 'field' => 'phone_number'))
  end

  %w[identifier tax_id].each do |field|
    it "identifies a contact with a duplicate #{field}" do
      value = field == 'tax_id' ? '12345678901' : 'existing-identifier'
      existing = Contact.create!(name: 'Existing', **{ field => value })

      post '/api/v1/contacts', params: { name: 'New', **{ field => value } }, headers: headers, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(json_response.dig('error', 'details', 'contacts')).to include(hash_including('id' => existing.id, 'field' => field))
    end
  end

  it 'preserves the ordinary validation response for invalid nonduplicate data' do
    post '/api/v1/contacts', params: { name: 'New', email: 'not-an-email' }, headers: headers, as: :json

    expect(response).to have_http_status(:unprocessable_entity)
    expect(json_response.dig('error', 'code')).to eq('VALIDATION_ERROR')
  end

  { 'email' => 'race@example.com', 'identifier' => 'race-id', 'tax_id' => '12345678901' }.each do |field, value|
    it "identifies a #{field} conflict detected by the database after validation" do
      existing = Contact.create!(name: 'Concurrent contact', **{ field => value })
      allow(Contact).to receive(:all).and_call_original
      allow(Contact.all).to receive(:new).and_wrap_original do |original, *args|
        original.call(*args).tap { |contact| allow(contact).to receive(:valid?).and_return(true) }
      end

      expect do
        post '/api/v1/contacts', params: { name: 'New', **{ field => value } }, headers: headers, as: :json
      end.not_to change(Contact, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(json_response.dig('error', 'code')).to eq('RESOURCE_ALREADY_EXISTS')
      expect(json_response.dig('error', 'details', 'contacts')).to include(
        hash_including('id' => existing.id, 'field' => field)
      )
    end
  end
end

RSpec.describe 'Duplicate contact permissions', type: :request do
  let(:user) { User.create!(name: 'Contacts Test', email: "contacts-#{SecureRandom.hex(4)}@example.com") }
  let(:permissions) { %w[contacts.create] }

  before do
    actor = user
    allow(Api::BaseController).to receive(:before_action).and_call_original
    allow_any_instance_of(Api::BaseController).to receive(:authenticate_request!) do # rubocop:disable RSpec/AnyInstance
      Current.user = actor
      Current.evo_permission_cache = {}
    end
    allow(EvoExtensionPoints::PermissionResolver).to receive(:allowed?) do |**arguments|
      permissions.include?(arguments[:permission_key])
    end
  end

  after { Current.reset }

  it 'does not expose the existing contact to a user without read permission' do
    Contact.create!(name: 'Private contact', email: 'private@example.com')

    post '/api/v1/contacts', params: { name: 'New', email: 'private@example.com' }, as: :json

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.dig('error', 'code')).to eq('RESOURCE_ALREADY_EXISTS')
    expect(response.parsed_body.dig('error', 'details', 'fields')).to include('email')
    expect(response.parsed_body.dig('error', 'details', 'contacts')).to eq([])
    expect(response.body).not_to include('Private contact')
  end

  it 'identifies the existing contact when the user also has read permission' do
    permissions << 'contacts.read'
    existing = Contact.create!(name: 'Visible contact', email: 'visible@example.com')

    post '/api/v1/contacts', params: { name: 'New', email: 'visible@example.com' }, as: :json

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.dig('error', 'details', 'contacts')).to include(
      hash_including('id' => existing.id, 'name' => 'Visible contact', 'field' => 'email')
    )
  end

  it 'does not expose contact data for a database conflict without read permission' do
    Contact.create!(name: 'Private contact', email: 'race@example.com')
    allow(Contact).to receive(:all).and_call_original
    allow(Contact.all).to receive(:new).and_wrap_original do |original, *args|
      original.call(*args).tap { |contact| allow(contact).to receive(:valid?).and_return(true) }
    end

    post '/api/v1/contacts', params: { name: 'New', email: 'race@example.com' }, as: :json

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.dig('error', 'details', 'contacts')).to eq([])
    expect(response.body).not_to include('Private contact')
  end

  it 'requires permission to create before checking for duplicate contacts' do
    permissions.clear
    Contact.create!(name: 'Private contact', email: 'private@example.com')

    post '/api/v1/contacts', params: { name: 'New', email: 'private@example.com' }, as: :json

    expect(response).to have_http_status(:forbidden)
    expect(response.body).not_to include('Private contact')
  end
end

RSpec.describe Api::V1::ContactsController, type: :controller do
  describe '#listable_contacts' do
    subject(:listable_contact_ids) { controller.send(:listable_contacts).pluck(:id) }

    let!(:resolved_contact) { Contact.create!(name: 'Has Email', email: 'has-email@example.com') }
    let!(:name_only_contact) { Contact.create!(name: 'Name Only Contact') }
    let!(:blank_name_contact) { Contact.create!(name: '   ') }

    before do
      allow(controller).to receive(:params).and_return(ActionController::Parameters.new)
    end

    after do
      Current.reset
    end

    it 'includes contacts with resolved identity and contacts with only name' do
      expect(listable_contact_ids).to include(resolved_contact.id, name_only_contact.id)
      expect(listable_contact_ids).not_to include(blank_name_contact.id)
    end
  end

  describe '#invalid_contact_labels_payload?' do
    subject(:invalid_payload) { controller.send(:invalid_contact_labels_payload?) }

    before do
      allow(controller).to receive(:params).and_return(ActionController::Parameters.new(raw_params))
      allow(controller).to receive(:permitted_params).and_return(ActionController::Parameters.new(permitted_params))
    end

    context 'when labels is a string in raw payload' do
      let(:raw_params) { { labels: 'vip' } }
      let(:permitted_params) { {} }

      it 'returns true' do
        expect(invalid_payload).to be(true)
      end
    end

    context 'when labels contains blank values' do
      let(:raw_params) { { labels: ['vip', ' '] } }
      let(:permitted_params) { { labels: ['vip', ' '] } }

      it 'returns true' do
        expect(invalid_payload).to be(true)
      end
    end

    context 'when labels is a valid string array' do
      let(:raw_params) { { labels: [' vip ', 'sales'] } }
      let(:permitted_params) { { labels: [' vip ', 'sales'] } }

      it 'returns false' do
        expect(invalid_payload).to be(false)
      end
    end
  end

  describe '#contact_create_params' do
    subject(:create_params) { controller.send(:contact_create_params) }

    before do
      allow(controller).to receive(:permitted_params).and_return(
        ActionController::Parameters.new(
          name: 'John',
          email: 'john@example.com',
          labels: [' vip ', 'sales'],
          avatar_url: 'https://example.com/avatar.png',
          company_ids: ['1']
        )
      )
    end

    it 'maps labels to label_list and removes unsupported keys' do
      expect(create_params.to_unsafe_h).to include('name' => 'John', 'email' => 'john@example.com')
      expect(create_params[:label_list]).to eq(['vip', 'sales'])
      expect(create_params).not_to have_key(:labels)
      expect(create_params).not_to have_key(:avatar_url)
      expect(create_params).not_to have_key(:company_ids)
    end
  end
end

RSpec.describe 'Api::V1::ContactsController', type: :request do
  describe 'DELETE /api/v1/contacts/:id' do
    let(:user) { User.create!(email: "contacts-delete-#{SecureRandom.hex(4)}@example.com", name: 'Test User') }
    let(:contact) { Contact.create!(name: 'Test Contact', email: 'contact@example.com') }
    let(:headers) do
      {
        'X-Service-Token' => 'spec-service-token'
      }
    end

    before do
      ENV['EVOAI_CRM_API_TOKEN'] = 'spec-service-token'
      Current.user = user
    end

    after do
      ENV.delete('EVOAI_CRM_API_TOKEN')
      Current.reset
    end

    context 'when contact has pipeline items directly linked (leads)' do
      let!(:pipeline) { Pipeline.create!(name: 'Test Pipeline', pipeline_type: 'sales', created_by: user) }
      let!(:pipeline_stage) { PipelineStage.create!(pipeline: pipeline, name: 'Stage 1', position: 1) }
      let!(:pipeline_item) do
        PipelineItem.create!(
          pipeline: pipeline,
          pipeline_stage: pipeline_stage,
          contact: contact,
          entered_at: Time.current
        )
      end

      it 'deletes the contact and removes all directly linked pipeline items' do
        expect(PipelineItem.exists?(pipeline_item.id)).to be true

        delete "/api/v1/contacts/#{contact.id}", headers: headers

        expect(response).to have_http_status(:ok)
        expect(Contact.exists?(contact.id)).to be false
        expect(PipelineItem.exists?(pipeline_item.id)).to be false
      end
    end

    context 'when contact has pipeline items linked via conversations (deals)' do
      let!(:channel_deals) { Channel::Api.create! }
      let!(:inbox) { Inbox.create!(name: 'Test Inbox', channel: channel_deals) }
      let!(:contact_inbox) { ContactInbox.create!(contact: contact, inbox: inbox, source_id: SecureRandom.hex(8)) }
      let!(:conversation) { Conversation.create!(inbox: inbox, contact: contact, contact_inbox: contact_inbox) }
      let!(:pipeline) { Pipeline.create!(name: 'Test Pipeline', pipeline_type: 'custom', created_by: user) }
      let!(:pipeline_stage) { PipelineStage.create!(pipeline: pipeline, name: 'Stage 1', position: 1) }
      let!(:pipeline_item) do
        PipelineItem.create!(
          pipeline: pipeline,
          pipeline_stage: pipeline_stage,
          conversation: conversation,
          entered_at: Time.current
        )
      end

      it 'deletes the contact and removes all pipeline items linked via conversations' do
        expect(PipelineItem.exists?(pipeline_item.id)).to be true
        expect(pipeline_item.conversation_id).to eq(conversation.id)

        delete "/api/v1/contacts/#{contact.id}", headers: headers

        expect(response).to have_http_status(:ok)
        expect(Contact.exists?(contact.id)).to be false
        expect(PipelineItem.exists?(pipeline_item.id)).to be false
      end
    end

    # EVO-2186: macro_executions has a FK to conversations with no dependent: :destroy,
    # so destroying the conversation used to raise PG::ForeignKeyViolation -> 422.
    context 'when contact has a conversation with macro_executions' do
      let!(:channel_macro) { Channel::Api.create! }
      let!(:inbox) { Inbox.create!(name: 'Test Inbox', channel: channel_macro) }
      let!(:contact_inbox) { ContactInbox.create!(contact: contact, inbox: inbox, source_id: SecureRandom.hex(8)) }
      let!(:conversation) { Conversation.create!(inbox: inbox, contact: contact, contact_inbox: contact_inbox) }
      let!(:macro) { Macro.create!(name: 'Test Macro', actions: {}, created_by: user, updated_by: user) }
      let!(:macro_execution) { MacroExecution.create!(macro: macro, conversation: conversation, user: user) }

      it 'deletes the contact without a FK violation, removing macro_executions' do
        expect(MacroExecution.exists?(macro_execution.id)).to be true

        delete "/api/v1/contacts/#{contact.id}", headers: headers

        expect(response).to have_http_status(:ok)
        expect(Contact.exists?(contact.id)).to be false
        expect(MacroExecution.exists?(macro_execution.id)).to be false
      end
    end

    context 'when contact has both direct and conversation-linked pipeline items' do
      let!(:channel_both) { Channel::Api.create! }
      let!(:inbox) { Inbox.create!(name: 'Test Inbox', channel: channel_both) }
      let!(:contact_inbox) { ContactInbox.create!(contact: contact, inbox: inbox, source_id: SecureRandom.hex(8)) }
      let!(:conversation) { Conversation.create!(inbox: inbox, contact: contact, contact_inbox: contact_inbox) }
      let!(:lead_pipeline) { Pipeline.create!(name: 'Lead Pipeline', pipeline_type: 'sales', created_by: user) }
      let!(:deal_pipeline) { Pipeline.create!(name: 'Deal Pipeline', pipeline_type: 'custom', created_by: user) }
      let!(:lead_stage) { PipelineStage.create!(pipeline: lead_pipeline, name: 'Stage 1', position: 1) }
      let!(:deal_stage) { PipelineStage.create!(pipeline: deal_pipeline, name: 'Stage 1', position: 1) }
      let!(:lead_item) do
        PipelineItem.create!(
          pipeline: lead_pipeline,
          pipeline_stage: lead_stage,
          contact: contact,
          entered_at: Time.current
        )
      end
      let!(:deal_item) do
        PipelineItem.create!(
          pipeline: deal_pipeline,
          pipeline_stage: deal_stage,
          conversation: conversation,
          entered_at: Time.current
        )
      end

      it 'deletes the contact and removes all related pipeline items (both types)' do
        expect(PipelineItem.exists?(lead_item.id)).to be true
        expect(PipelineItem.exists?(deal_item.id)).to be true

        delete "/api/v1/contacts/#{contact.id}", headers: headers

        expect(response).to have_http_status(:ok)
        expect(Contact.exists?(contact.id)).to be false
        expect(PipelineItem.exists?(lead_item.id)).to be false
        expect(PipelineItem.exists?(deal_item.id)).to be false
      end
    end

    context 'when contact has no pipeline items' do
      it 'deletes the contact successfully' do
        delete "/api/v1/contacts/#{contact.id}", headers: headers

        expect(response).to have_http_status(:ok)
        expect(Contact.exists?(contact.id)).to be false
      end
    end

    context 'when contact has messages with attachments (EVO-973 regression)' do
      let!(:channel_att) { Channel::Api.create! }
      let!(:inbox_att) { Inbox.create!(name: 'Attachment Inbox', channel: channel_att) }
      let!(:contact_inbox_att) { ContactInbox.create!(contact: contact, inbox: inbox_att, source_id: SecureRandom.hex(8)) }
      let!(:conversation_att) { Conversation.create!(inbox: inbox_att, contact: contact, contact_inbox: contact_inbox_att) }
      let!(:message_att) do
        Message.create!(
          conversation: conversation_att,
          inbox: inbox_att,
          content: 'media',
          message_type: :incoming,
          sender: contact
        )
      end
      let!(:attachment) do
        Attachment.create!(
          attachable: message_att,
          file_type: :image,
          external_url: 'https://example.com/test.jpg'
        )
      end

      it 'deletes contact and cascades through message attachments without PG::UndefinedColumn' do
        delete "/api/v1/contacts/#{contact.id}", headers: headers

        expect(response).to have_http_status(:ok)
        expect(Contact.exists?(contact.id)).to be false
        expect(Attachment.exists?(attachment.id)).to be false
      end
    end

    context 'when contact deletion fails due to foreign key constraint' do
      let!(:channel_fk) { Channel::Api.create! }
      let!(:inbox) { Inbox.create!(name: 'Test Inbox', channel: channel_fk) }
      let!(:contact_inbox) { ContactInbox.create!(contact: contact, inbox: inbox, source_id: SecureRandom.hex(8)) }
      let!(:conversation) { Conversation.create!(inbox: inbox, contact: contact, contact_inbox: contact_inbox) }

      before do
        allow_any_instance_of(Contact).to receive(:destroy!).and_raise(
          ActiveRecord::StatementInvalid.new('PG::ForeignKeyViolation: foreign key constraint violation')
        )
      end

      it 'returns error response with OPERATION_NOT_ALLOWED code' do
        delete "/api/v1/contacts/#{contact.id}", headers: headers

        expect(response).to have_http_status(:unprocessable_entity)
        json_data = JSON.parse(response.body)
        expect(json_data['success']).to be false
        expect(json_data['error']['code']).to eq('OPERATION_NOT_ALLOWED')
        expect(json_data['error']['message']).to include('associated records that prevent deletion')
      end
    end

    context 'when contact cannot be destroyed due to validation errors' do
      before do
        contact.errors.add(:base, 'Cannot delete contact with active subscriptions')
        allow_any_instance_of(Contact).to receive(:destroy!).and_raise(
          ActiveRecord::RecordNotDestroyed.new('Contact could not be destroyed', contact)
        )
      end

      it 'returns error response with validation errors' do
        delete "/api/v1/contacts/#{contact.id}", headers: headers

        expect(response).to have_http_status(:unprocessable_entity)
        json_data = JSON.parse(response.body)
        expect(json_data['success']).to be false
        expect(json_data['error']['code']).to eq('OPERATION_NOT_ALLOWED')
        expect(json_data['error']['message']).to include('Cannot delete contact')
        expect(json_data['error']['details']['errors']).to be_present
      end
    end
  end

  describe 'AC2: Pipeline list endpoints after contact deletion' do
    let(:user) { User.create!(email: "contacts-ac2-#{SecureRandom.hex(4)}@example.com", name: 'Test User') }
    let(:contact) { Contact.create!(name: 'Test Contact', email: 'contact@example.com') }
    let(:pipeline) { Pipeline.create!(name: 'Test Pipeline', pipeline_type: 'sales', created_by: user) }
    let(:pipeline_stage) { PipelineStage.create!(pipeline: pipeline, name: 'Stage 1', position: 1) }
    let(:headers) do
      {
        'X-Service-Token' => 'spec-service-token'
      }
    end

    before do
      ENV['EVOAI_CRM_API_TOKEN'] = 'spec-service-token'
      Current.user = user
    end

    after do
      ENV.delete('EVOAI_CRM_API_TOKEN')
      Current.reset
    end

    it 'removes pipeline items linked to contact after contact deletion' do
      pipeline_item = PipelineItem.create!(
        pipeline: pipeline,
        pipeline_stage: pipeline_stage,
        contact: contact,
        entered_at: Time.current
      )

      delete "/api/v1/contacts/#{contact.id}", headers: headers
      expect(response).to have_http_status(:ok)

      expect(PipelineItem.exists?(pipeline_item.id)).to be false
    end

    it 'contact deletion cleans up associated pipeline items' do
      pipeline_item = PipelineItem.create!(
        pipeline: pipeline,
        pipeline_stage: pipeline_stage,
        contact: contact,
        entered_at: Time.current
      )

      delete "/api/v1/contacts/#{contact.id}", headers: headers
      expect(response).to have_http_status(:ok)

      expect(PipelineItem.exists?(pipeline_item.id)).to be false
      expect(Contact.exists?(contact.id)).to be false
    end
  end
end

RSpec.describe 'GET /api/v1/contacts/companies_list', type: :request do
  let(:user) { User.create!(email: "companies-list-#{SecureRandom.hex(4)}@example.com", name: 'Test User') }
  let(:headers) { { 'X-Service-Token' => 'spec-service-token' } }

  before do
    ENV['EVOAI_CRM_API_TOKEN'] = 'spec-service-token'
    Current.user = user
  end

  after do
    ENV.delete('EVOAI_CRM_API_TOKEN')
    Current.reset
  end

  # EVO-1887: a company is a structural entity, so it must be selectable even
  # without email/phone/identifier (previously hidden by resolved_contacts).
  it 'returns companies without contact info' do
    bare = Contact.create!(name: 'Bare Co', type: 'company')
    Contact.create!(name: 'Just a person', email: "p-#{SecureRandom.hex(4)}@example.com", type: 'person')

    get '/api/v1/contacts/companies_list', headers: headers

    expect(response).to have_http_status(:ok)
    payload = JSON.parse(response.body)['data']
    names = payload.map { |c| c['name'] }
    ids = payload.map { |c| c['id'] }
    expect(names).to include('Bare Co')
    expect(names).not_to include('Just a person')
    expect(ids).to include(bare.id)
  end
end
