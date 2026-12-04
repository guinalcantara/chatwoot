class Api::V1::Accounts::Conversations::MessagesController < Api::V1::Accounts::Conversations::BaseController
  before_action :ensure_api_inbox, only: :update

  def index
    @messages = message_finder.perform
  end

  def create
    user = Current.user || @resource
    mb = Messages::MessageBuilder.new(user, @conversation, params)
    @message = mb.perform
  rescue StandardError => e
    render_could_not_create_error(e.message)
  end

  def update
    return update_content if params.key?(:content)
    return update_edit_error if params.key?(:edit_error)
    return update_source_id if params.key?(:source_id)

    Messages::StatusUpdateService.new(message, permitted_params[:status], permitted_params[:external_error]).perform
    @message = message
  end

  def destroy
    ActiveRecord::Base.transaction do
      # keeps the forward marker so replies to a deleted forward stay out of this conversation
      message.update!(content: I18n.t('conversations.messages.deleted'), content_type: :text,
                      content_attributes: message.content_attributes.slice('forwarded_message_id').merge(deleted: true))
      message.attachments.destroy_all
    end
  end

  def retry
    return if message.blank?

    ::SendReplyJob.perform_later(message.id) if claim_message_retry
  rescue StandardError => e
    render_could_not_create_error(e.message)
  end

  def translate
    return head :ok if already_translated_content_available?

    translated_content = translate_message

    if translated_content.present?
      translations = {}
      translations[permitted_params[:target_language]] = translated_content
      translations = message.translations.merge!(translations) if message.translations.present?
      message.update!(translations: translations, translation_provider: translation_provider)
    end

    render json: { content: translated_content }
  rescue Integrations::GoogleTranslate::Client::InvalidCredentials => e
    render_could_not_create_error(e.message)
  rescue Google::Cloud::Error => e
    # `details` carries the clean human message; `message` includes gRPC debug noise
    render_could_not_create_error(e.details.presence || e.message)
  end

  private

  def translation_provider
    'google_translate'
  end

  def translate_message
    hook = Current.account.hooks.find_by(app_id: 'google_translate')
    Integrations::GoogleTranslate::ProcessorService.new(hook: hook).translate_message(message, permitted_params[:target_language]) if hook
  end

  def message
    @message ||= @conversation.messages.find(permitted_params[:id])
  end

  def message_finder
    @message_finder ||= MessageFinder.new(@conversation, params)
  end

  def claim_message_retry
    message.with_lock do
      next false unless message.failed?

      Messages::StatusUpdateService.new(message, 'sent').perform
      clear_source_id unless @conversation.inbox.api? || @conversation.inbox.web_widget?
      true
    end
  end

  def clear_source_id
    Rails.logger.info "Cleared older source ID #{message.source_id} for message #{message.id}" if message.source_id.present?
    message.update!(source_id: nil)
  end

  def permitted_params
    params.permit(:id, :target_language, :status, :external_error, :content, :edit_error, :source_id)
  end

  def update_source_id
    return render_could_not_create_error(I18n.t('conversations.messages.editing.unsupported')) unless editing_supported?

    source_id = permitted_params[:source_id]
    unless source_id.is_a?(String) && source_id.match?(/\AWAID:\S{1,500}\z/)
      return render_could_not_create_error(I18n.t('conversations.messages.editing.invalid_source_id'))
    end
    return render_could_not_create_error(I18n.t('conversations.messages.editing.not_editable')) unless message.outgoing?

    message.update!(source_id: source_id)
    @message = message
  end

  def update_edit_error
    return render_could_not_create_error(I18n.t('conversations.messages.editing.unsupported')) unless editing_supported?

    error = permitted_params[:edit_error]
    return render_could_not_create_error(I18n.t('conversations.messages.editing.invalid_error')) unless error.is_a?(String) && error.length <= 500

    message.update!(content_attributes: message.content_attributes.merge(edit_error: error))
    @message = message
  end

  def update_content
    content = permitted_params[:content]
    unless content.is_a?(String) && content.strip.present?
      return render_could_not_create_error(I18n.t('conversations.messages.editing.invalid_content'))
    end
    return render_could_not_create_error(I18n.t('conversations.messages.editing.unsupported')) unless editing_supported?

    message.with_lock do
      return render_could_not_create_error(I18n.t('conversations.messages.editing.not_editable')) unless editable_message?
      return render_could_not_create_error(I18n.t('conversations.messages.editing.unchanged')) if message.content == content

      message.update!(content: content, content_attributes: message.content_attributes.merge(edited: true, edit_request_id: SecureRandom.uuid,
                                                                                             edit_error: nil))
    end
    @message = message
  end

  def editing_supported?
    @conversation.inbox.channel.supports_message_editing?
  end

  def editable_message?
    editable_message_type? && editable_message_origin?
  end

  def editable_message_type?
    [message.outgoing?, !message.private?, message.text?, message.attachments.empty?, !message.failed?,
     message.additional_attributes['template_params'].blank?, message.additional_attributes['campaign_id'].blank?].all?
  end

  def editable_message_origin?
    message.source_id.present? && message.sender == Current.user && message.created_at > 15.minutes.ago
  end

  def already_translated_content_available?
    message.translations.present? && message.translations[permitted_params[:target_language]].present?
  end

  # API inbox check
  def ensure_api_inbox
    return if @conversation.inbox.api?
    if params.key?(:content) || params.key?(:source_id)
      return render_could_not_create_error(I18n.t('conversations.messages.editing.unsupported'))
    end

    render json: { error: 'Message status update is only allowed for API inboxes' }, status: :forbidden
  end
end

Api::V1::Accounts::Conversations::MessagesController.prepend_mod_with('Api::V1::Accounts::Conversations::MessagesController')
