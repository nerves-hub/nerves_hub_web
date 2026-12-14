defmodule NervesHub.Emails.VerifyEmailTemplate do
  use MjmlEEx, mjml_template: "verify_email_template.mjml.eex"
  use NervesHubWeb, :html

  alias NervesHub.Emails.ClosingBlock

  def text_render(assigns) do
    ~H"""
    Hi {@user_name},

    You asked to verify the email address on your {@platform_name} account.

    Please use the link below, while signed in to {@platform_name}, to verify it. Then the organizations that invite you show up on your account page, where you can join them.

    {@verification_url}

    If you didn't ask for this, you can ignore this email and nothing will change.

    <ClosingBlock.text_support_section />
    """noformat
  end
end
