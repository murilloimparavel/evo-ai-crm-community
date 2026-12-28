# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'CustomAttributeDefinition enum mapping' do
  it 'defines datetime display type mapped to 8' do
    expect(CustomAttributeDefinition.attribute_display_types.fetch('datetime')).to eq(8)
  end
end
