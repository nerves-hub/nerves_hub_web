defmodule NervesHub.Integrations.ListeningTest do
  use NervesHub.DataCase, async: true

  alias NervesHub.Accounts.Scope
  alias NervesHub.Fixtures
  alias NervesHub.Integrations
  alias NervesHub.Webhooks

  @awaiting "deployment_group.workflow_step.awaiting_approval"

  setup do
    user = Fixtures.user_fixture()
    org = Fixtures.org_fixture(user)
    product = Fixtures.product_fixture(user, org)

    %{product: product, scope: %Scope{org: org, product: product, user: user}}
  end

  test "names each enabled webhook that wants the event, by its description or its host", %{
    scope: scope,
    product: product
  } do
    {:ok, _} =
      Webhooks.create_webhook(scope, %{
        "url" => "https://hooks.example.com/a",
        "description" => "Release pipeline",
        "events" => [@awaiting]
      })

    {:ok, _} = Webhooks.create_webhook(scope, %{"url" => "https://ci.example.com/b", "events" => [@awaiting]})
    {:ok, _} = Webhooks.create_webhook(scope, %{"url" => "https://other.example.com", "events" => ["device.connected"]})

    assert Integrations.listening(product.id, @awaiting) == [
             %{kind: :webhook, name: "ci.example.com"},
             %{kind: :webhook, name: "Release pipeline"}
           ]
  end

  test "is empty when nothing hears the product", %{product: product} do
    assert Integrations.listening(product.id, @awaiting) == []
  end
end
