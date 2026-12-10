require 'rails_helper'

RSpec.describe KnowledgeEntry, type: :model do
  it 'indexes only published matching knowledge' do
    published = described_class.create!(title: 'Endereço da empresa', body: 'Rua das Flores',
                                        content_type: 'company', account_scope: 'community', status: 'published')
    described_class.create!(title: 'Endereço antigo', body: 'Rua desativada',
                            content_type: 'company', account_scope: 'community', status: 'draft')

    expect(described_class.search_published('endereço').pluck(:id)).to eq([published.id])
  end

  it 'rejects unsupported content types and malformed tags' do
    entry = described_class.new(title: 'Teste', body: 'Texto', content_type: 'price', tags: ['ok', 1])
    expect(entry).not_to be_valid
  end

  it 'matches question phrasing through its lexical content without broadening to unrelated words' do
    address = described_class.create!(title: 'Endereço da Central de Reservas', body: 'Endereço de teste',
                                       content_type: 'company', account_scope: 'community', status: 'published')
    unrelated = described_class.create!(title: 'Preço e disponibilidade', body: 'Diária e calendário',
                                        content_type: 'faq', account_scope: 'community', status: 'published')

    expect(described_class.search_published('Onde fica a Central de Reservas?').pluck(:id)).to include(address.id)
    expect(described_class.search_published('Tem vaga amanhã e quanto custa a diária?')).to be_empty
    expect(described_class.search_published('Onde fica a Central de Reservas?').pluck(:id)).not_to include(unrelated.id)
  end

  it 'matches explicit check-in and early-entry phrases with narrow lexical aliases' do
    checkin = described_class.create!(title: 'Regra de check-in', body: 'O check-in ocorre às 14:00.',
                                      content_type: 'rule', account_scope: 'community', status: 'published')
    early = described_class.create!(title: 'Entrada antecipada', body: 'A entrada antecipada depende da disponibilidade.',
                                     content_type: 'rule', account_scope: 'community', status: 'published')

    expect(described_class.search_published('Que horas posso fazer check-in?').pluck(:id)).to include(checkin.id)
    expect(described_class.search_published('Consigo chegar mais cedo?').pluck(:id)).to include(early.id)
    expect(described_class.search_published('Qual é a taxa do check-in?')).to be_empty
    expect(described_class.search_published('Que horas é o check-in depois da piscina?')).to be_empty
    expect(described_class.search_published('Qual o horário de check-in com cachorro?')).to be_empty
    expect(described_class.search_published('Não posso entrar mais cedo?')).to be_empty
    expect(described_class.search_published('Quanto custa chegar mais cedo?')).to be_empty
  end
end
