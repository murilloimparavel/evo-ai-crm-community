class Api::V1::Conversations::AssignmentsController < Api::V1::Conversations::BaseController
  require_permissions({
    create: 'conversations.update',
    claim: 'conversations.update'
  })

  # assigns agent/team to a conversation
  def create
    if service_authenticated? && params[:bot_handoff] == true
      assign_for_handoff
    elsif params.key?(:assignee_id)
      set_agent
    elsif params.key?(:team_id)
      set_team
    else
      error_response(
        ApiErrorCodes::MISSING_REQUIRED_FIELD,
        'Either assignee_id or team_id is required',
        status: :bad_request
      )
    end
  end

  # A retry by the same agent is safe. Never use set_agent here.
  def claim
    id = params[:assignee_id]
    return unresolvable_id(:assignee_id, 'Assignee not found') unless id.is_a?(String) && id.present?

    agent = User.find_by(id: id)
    return unresolvable_id(:assignee_id, 'Assignee not found') unless agent

    return render json: { error: 'conversation_unavailable' }, status: :conflict unless claim_for(agent)

    render json: { conversation_id: @conversation.id, assignee_id: agent.id }, status: :ok
  end

  private

  # A delayed tool invocation must not replace a human who has already
  # claimed the conversation or change the owner of a closed conversation.
  def assign_for_handoff
    @conversation.with_lock do
      fields = %i[assignee_id team_id].select { |field| params.key?(field) }
      field = fields.first
      valid = fields.one? && handoff_id?(params[field])
      valid &&= @conversation.pending? || @conversation.open?
      valid &&= @conversation[field].blank? || @conversation[field].to_s == params[field].to_s
      valid &&= @conversation.assignee_id.blank? if field == :team_id
      unless valid
        render json: { code: 'ERR_HANDOFF_DESTINATION' }, status: :conflict
        next
      end

      if params[:open_on_assignment] == true
        open_assigned_handoff(field)
      else
        field == :assignee_id ? set_agent : set_team
      end
    end
  end

  # Still inside the conversation lock. A lost response must not strand
  # an assigned conversation in the bot queue before the confirmation call.
  def open_assigned_handoff(field)
    members = @conversation.inbox.members
    id = params[field]
    reachable = if field == :team_id
                  Team.exists?(id: id) && members.exists?(id: TeamMember.where(team_id: id).select(:user_id))
                else
                  @conversation.team_id.nil? && members.exists?(id: id)
                end
    return render json: { code: 'ERR_HANDOFF_DESTINATION' }, status: :conflict unless reachable

    @conversation.update!(field => id) if @conversation[field].blank?
    @conversation.bot_handoff! if @conversation.pending? || @conversation.label_list.include?('crcn_ia_conversando')
    success_response(data: @conversation.slice(:status, :assignee_id, :team_id), message: 'Handoff assigned')
  end

  def handoff_id?(value)
    (value.is_a?(String) || value.is_a?(Integer)) && value.present?
  end

  def claim_for(agent)
    @conversation.with_lock do
      next false unless @conversation.open? || @conversation.pending?
      next false if @conversation.assignee_id.present? && @conversation.assignee_id != agent.id

      @conversation.update!(assignee: agent) if @conversation.assignee_id.nil?
      true
    end
  end

  def set_agent
    # Blank assignee_id is a legitimate intent to unassign (remove the agent).
    # A present-but-unresolvable id must NOT silently zero the existing assignee.
    if params[:assignee_id].blank?
      @conversation.update!(assignee: nil)
      return success_response(
        data: {},
        message: 'Agent assignment removed successfully'
      )
    end

    @agent = User.find_by(id: params[:assignee_id])
    return unresolvable_id(:assignee_id, 'Assignee not found') if @agent.nil?

    @conversation.update!(assignee: @agent)
    success_response(
      data: { assignee: UserSerializer.serialize(@agent) },
      message: 'Agent assigned successfully'
    )
  end

  def set_team
    # Blank team_id is a legitimate intent to unassign (remove the team).
    # A present-but-unresolvable id must NOT silently zero the existing team.
    if params[:team_id].blank?
      @conversation.update!(team: nil)
      return success_response(
        data: { team: nil },
        message: 'Team assignment removed successfully'
      )
    end

    @team = Team.find_by(id: params[:team_id])
    return unresolvable_id(:team_id, 'Team not found') if @team.nil?

    @conversation.update!(team: @team)
    success_response(
      data: { team: TeamSerializer.serialize(@team) },
      message: 'Team assigned successfully'
    )
  end

  # A present-but-unresolvable id is rejected WITHOUT touching the existing
  # assignee/team. Community has no account FK on User/Team, so "out of account"
  # is descoped to "unresolvable id" (see EVO-1914). Uses the positional
  # `error_response` signature (code, message) — a prior bug passed it by keyword
  # and masked the real error as a 500.
  def unresolvable_id(field, message)
    error_response(
      ApiErrorCodes::RESOURCE_NOT_FOUND,
      message,
      details: { field => params[field] },
      status: :not_found
    )
  end
end
