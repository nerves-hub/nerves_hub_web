defmodule NervesHubWeb.Layouts do
  use NervesHubWeb, :html

  alias NervesHub.Accounts.Org
  alias NervesHub.Accounts.Scope
  alias NervesHubWeb.Components.Fleet
  alias NervesHubWeb.Components.Pager
  alias NervesHubWeb.Components.ProductSidebar
  alias NervesHubWeb.Live.Org.IrohEndpoints
  alias Phoenix.LiveView.JS

  # Opens or closes a user menu and marks its button `aria-expanded`, which
  # styles the button as open. The sidebar footer's menu and the no-sidebar
  # header's use the defaults; the phone top bar's is `#phone-user-menu`.
  defp toggle_user_menu(menu \\ "#user-menu-container", toggle \\ "#user-menu-toggle") do
    %JS{}
    |> JS.toggle(
      in: {"ease-out duration-150", "opacity-0", "opacity-100"},
      out: {"ease-out duration-150", "opacity-100", "opacity-0"},
      to: menu
    )
    |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: toggle)
  end

  # Only ever closes the menu - used for Escape and click-away so those never
  # open the menu (JS.toggle would), and are no-ops when it's already closed.
  defp hide_user_menu(menu \\ "#user-menu-container", toggle \\ "#user-menu-toggle") do
    %JS{}
    |> JS.hide(
      transition: {"ease-out duration-150", "opacity-100", "opacity-0"},
      to: menu
    )
    |> JS.set_attribute({"aria-expanded", "false"}, to: toggle)
  end

  @doc false
  # The user menu's contents, rendered by the sidebar footer, a phone's top bar
  # and the no-sidebar header, so the theme buttons take their ids from
  # `theme_id`.
  attr(:user, :map, required: true)
  attr(:theme_id, :string, required: true)

  attr(:identity_class, :string,
    default: "flex",
    doc: "display class for the name and email at the top and their rule; hide them when the button already shows them"
  )

  attr(:pending_invites, :integer,
    default: 0,
    doc: "the invitations waiting on the user, which head the menu while there are any"
  )

  def user_menu_items(assigns) do
    ~H"""
    <div class={["items-center gap-2.5 px-2 pt-2 pb-2.5", @identity_class]}>
      <.user_avatar user={@user} class="shrink-0 text-ui" />
      <div class="flex min-w-0 flex-col gap-px">
        <span class="truncate text-ui/4 font-semibold text-content-strong">{@user.name}</span>
        <span class="truncate text-xs/4 text-content-muted">{@user.email}</span>
      </div>
    </div>
    <div aria-hidden="true" class={["py-1", @identity_class]}>
      <div class="h-px flex-1 bg-line-subtle"></div>
    </div>

    <.link
      :if={@pending_invites > 0}
      id={"#{@theme_id}-invitations"}
      navigate={~p"/account/invitations"}
      class={[user_menu_row_class(), "bg-base-800 text-content-strong light:bg-surface-muted"]}
    >
      <span class="lucide-mail--bold size-3.5 text-content-muted" aria-hidden="true"></span>
      <span class="flex-1">Invitations</span>
      <.badge tone="primary" count>{@pending_invites}</.badge>
    </.link>
    <.link navigate={~p"/account"} class={user_menu_row_class()}>
      <span class="lucide-user-round--bold size-3.5 text-content-faint group-hover:text-content-muted" aria-hidden="true"></span> Account
    </.link>
    <.link navigate={~p"/account/tokens"} class={user_menu_row_class()}>
      <span class="lucide-key-round--bold size-3.5 text-content-faint group-hover:text-content-muted" aria-hidden="true"></span> Access tokens
    </.link>
    <.link navigate={~p"/orgs"} class={user_menu_row_class()}>
      <span class="lucide-building--bold size-3.5 text-content-faint group-hover:text-content-muted" aria-hidden="true"></span> Organizations
    </.link>

    <div aria-hidden="true" class="flex py-1">
      <div class="h-px flex-1 bg-line-subtle"></div>
    </div>

    <a href="https://docs.nerves-hub.org" target="_blank" rel="noopener noreferrer" class={user_menu_row_class()}>
      <span class="lucide-book-open-text--bold size-3.5 text-content-faint group-hover:text-content-muted" aria-hidden="true"></span>
      <span class="flex-1">Documentation</span>
      <span class="lucide-arrow-up-right--bold size-3 text-content-faint" aria-hidden="true"></span>
    </a>

    <div class="flex h-9 items-center gap-2 rounded pr-1 pl-2 text-ui/4 text-content-body">
      <span class="lucide-contrast--bold size-3.5 text-content-faint" aria-hidden="true"></span>
      <span class="flex-1">Theme</span>
      <div id={"#{@theme_id}-selector"} phx-update="ignore" class="flex gap-0.5 rounded-md border border-line-subtle bg-surface-muted p-0.5">
        <button
          :for={{option, label, icon} <- [{"light", "Light theme", "lucide-sun--bold"}, {"dark", "Dark theme", "lucide-moon--bold"}, {"system", "System theme", "lucide-monitor--bold"}]}
          id={"#{@theme_id}-#{option}"}
          type="button"
          aria-label={label}
          title={label}
          phx-hook="ThemeSwitcher"
          data-theme-option={option}
          class="theme-selectors flex h-5.5 w-6.5 cursor-pointer items-center justify-center rounded text-content-faint hover:text-content-strong data-[selected=true]:bg-base-700 data-[selected=true]:text-content-strong data-[selected=true]:shadow-control light:data-[selected=true]:bg-surface-raised"
        >
          <span class={[icon, "size-3.25"]} aria-hidden="true"></span>
        </button>
      </div>
    </div>

    <div aria-hidden="true" class="flex py-1">
      <div class="h-px flex-1 bg-line-subtle"></div>
    </div>

    <.link href={~p"/logout"} class={user_menu_row_class()}>
      <span class="lucide-log-out--bold size-3.5 text-content-faint group-hover:text-content-muted" aria-hidden="true"></span> Log out
    </.link>
    """
  end

  attr(:count, :integer, required: true, doc: "the invitations waiting on the user, the scope's `pending_invites`")
  attr(:class, :any, default: "ring-surface-muted", doc: "the dot's ring, in the colour behind the avatar")
  slot(:inner_block, required: true, doc: "the avatar")

  # The user's avatar, with a dot on it while invitations are waiting on them.
  # The avatar clips what's inside it, so the dot sits on a wrapper.
  defp invites_dot(assigns) do
    ~H"""
    <span class="relative inline-flex shrink-0">
      {render_slot(@inner_block)}
      <span
        :if={@count > 0}
        class={["invites-dot absolute -top-0.5 -right-0.5 size-2.5 rounded-full bg-primary ring-2 light:bg-indigo-600", @class]}
        aria-hidden="true"
      ></span>
    </span>
    """
  end

  # What a screen reader announces for the button that opens the user menu.
  defp profile_label(%{pending_invites: count}) when count > 0,
    do: "Your profile, " <> Fleet.count_noun(count, "invitation", "invitations")

  defp profile_label(_scope), do: "Your profile"

  defp user_menu_row_class(),
    do:
      "group flex h-8 shrink-0 items-center gap-2 rounded px-2 text-ui/4 text-content-body hover:bg-base-800 hover:text-content-strong light:hover:bg-surface-muted"

  # On a phone the sidebar is a drawer. An attribute rather than JS.show, so
  # the classes decide that it only hides below `sm`.
  defp show_sidebar(js \\ %JS{}) do
    js
    |> JS.set_attribute({"data-open", ""}, to: "#sidebar")
    |> JS.focus_first(to: "#sidebar")
  end

  defp hide_sidebar(js \\ %JS{}), do: JS.remove_attribute(js, "data-open", to: "#sidebar")

  embed_templates("layouts/*")

  attr(:flash, :map, required: true)
  attr(:current_scope, :map, required: true)
  attr(:tab, :atom, required: true, doc: "the selected tab, the `sidebar_tab` the page sets")
  attr(:counts, :map, required: true, doc: "`@org_counts`, which `NervesHubWeb.Mounts.OrgCounts` assigns")
  slot(:actions, doc: "buttons at the right of the header, shown from md up")
  slot(:inner_block, required: true)

  @doc """
  An organization's pages: its name and counts in a header, a row of tabs
  for its sections, and the page centered under them.

  A page using it mounts `NervesHubWeb.Mounts.OrgCounts` for `@org_counts`,
  and heads its content with `org_heading/1`.
  """
  def org(assigns)

  attr(:flash, :map, required: true)
  attr(:current_scope, :map, required: true)
  attr(:tab, :atom, required: true, doc: "the selected tab: `:profile`, `:tokens` or `:invitations`")
  slot(:inner_block, required: true)

  @doc """
  The signed in user's account pages: their avatar, name and email in a
  header, a row of tabs for its sections, and the page centered under them,
  laid out like `org/1`.
  """
  def account(assigns)

  # "you@example.com · Member of 2 organizations · Since March 2025"
  defp account_summary(user) do
    orgs = if Ecto.assoc_loaded?(user.orgs), do: length(user.orgs)

    [
      user.email,
      orgs && "Member of " <> Fleet.count_noun(orgs, "organization", "organizations"),
      # The month is UTC's, which is near enough for when someone joined.
      "Since " <> Calendar.strftime(user.inserted_at, "%B %Y")
    ]
  end

  # Each icon is spelled out in full, regular and bold, so Tailwind finds the
  # class names in this file. Invitations counts those waiting, while there
  # are any.
  defp account_tabs(scope) do
    [
      %{
        key: :profile,
        label: "Profile",
        path: ~p"/account",
        icon: "lucide-user-round",
        selected_icon: "lucide-user-round--bold",
        count: nil
      },
      %{
        key: :tokens,
        label: "Access tokens",
        path: ~p"/account/tokens",
        icon: "lucide-key",
        selected_icon: "lucide-key--bold",
        count: nil
      },
      %{
        key: :invitations,
        label: "Invitations",
        path: ~p"/account/invitations",
        icon: "lucide-mail",
        selected_icon: "lucide-mail--bold",
        count: if(scope.pending_invites > 0, do: scope.pending_invites)
      }
    ]
  end

  attr(:title, :string, required: true)

  attr(:back, :string,
    default: nil,
    doc: "where the back arrow goes, for a page inside a tab rather than the tab itself"
  )

  attr(:back_label, :string, default: "Back")
  slot(:actions, doc: "buttons at the end of the heading")
  slot(:inner_block, doc: "a line under the title")

  @doc """
  The heading of an organization or account page's content, under its tabs.
  The tabs' header holds the organization's or the user's name as the page's
  h1, so this is an h2.
  """
  def org_heading(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center justify-between gap-x-4 gap-y-3">
      <div class="flex min-w-0 items-center gap-2">
        <.link
          :if={@back}
          navigate={@back}
          aria-label={@back_label}
          title={@back_label}
          class="-ml-2 flex size-8 shrink-0 items-center justify-center rounded text-content-muted hover:bg-surface-muted hover:text-content-strong"
        >
          <span class="lucide-arrow-left size-4" aria-hidden="true"></span>
        </.link>
        <div class="min-w-0">
          <h2 class="text-section-title wrap-anywhere text-content-strong">{@title}</h2>
          <p :if={@inner_block != []} class="text-sm text-content-muted">{render_slot(@inner_block)}</p>
        </div>
      </div>
      <div :if={@actions != []} class="flex shrink-0 flex-wrap items-center gap-2">
        {render_slot(@actions)}
      </div>
    </div>
    """
  end

  # "3 products · 1,204 devices · 5 members", or, before there's a product,
  # what to do about it. `Fleet.separated/1` puts the dots between.
  defp org_summary(%{products: 0} = counts) do
    ["No products yet", Fleet.count_noun(counts.members, "member", "members")]
  end

  defp org_summary(counts) do
    [
      Fleet.count_noun(counts.products, "product", "products"),
      Fleet.count_noun(counts.devices, "device", "devices"),
      Fleet.count_noun(counts.members, "member", "members")
    ]
  end

  # Each icon is spelled out in full, regular and bold, so Tailwind finds the
  # class names in this file.
  defp org_tabs(%Scope{org: %Org{} = org} = scope, counts) do
    [
      %{
        key: :products,
        label: "Products",
        path: ~p"/org/#{org}",
        icon: "lucide-package",
        selected_icon: "lucide-package--bold",
        count: nil
      },
      %{
        key: :users,
        label: "Users",
        path: ~p"/org/#{org}/settings/users",
        icon: "lucide-users",
        selected_icon: "lucide-users--bold",
        count: counts.members
      },
      %{
        key: :roles,
        label: "Roles",
        path: ~p"/org/#{org}/settings/roles",
        icon: "lucide-shield-user",
        selected_icon: "lucide-shield-user--bold",
        count: nil
      },
      %{
        key: :signing_keys,
        label: "Signing keys",
        path: ~p"/org/#{org}/settings/keys",
        icon: "lucide-key-round",
        selected_icon: "lucide-key-round--bold",
        count: counts.signing_keys
      },
      %{
        key: :certificates,
        label: "Certificates",
        path: ~p"/org/#{org}/settings/certificates",
        icon: "lucide-shield-check",
        selected_icon: "lucide-shield-check--bold",
        count: counts.certificates
      },
      # Iroh endpoints span all of the org's devices.
      IrohEndpoints.enabled?() && not Scope.devices_limited?(scope) &&
        %{
          key: :iroh_endpoints,
          label: "Iroh endpoints",
          path: ~p"/org/#{org}/settings/iroh-endpoints",
          icon: "lucide-waypoints",
          selected_icon: "lucide-waypoints--bold",
          count: nil
        },
      %{
        key: :integrations,
        label: "Integrations",
        path: ~p"/org/#{org}/settings/integrations",
        icon: "lucide-webhook",
        selected_icon: "lucide-webhook--bold",
        count: nil
      },
      %{
        key: :settings,
        label: "Settings",
        path: ~p"/org/#{org}/settings",
        icon: "lucide-settings",
        selected_icon: "lucide-settings--bold",
        count: nil
      }
    ]
    |> Enum.filter(& &1)
  end

  @doc """
  How a tab links to its path.

  Tabs patch by default, which is what a page whose tabs are `live_action`s of
  one LiveView wants — the device and deployment group pages. A tab whose
  target is a *different* LiveView cannot be patched to, so it opts into
  `navigate` by setting `navigate: true` on the slot.
  """
  def tab_target(%{navigate: true} = nav), do: %{navigate: nav.path}
  def tab_target(nav), do: %{patch: nav.path}

  def featurebase_sdk(%{current_scope: scope, app_id: app_id} = assigns) when is_nil(scope) or is_nil(app_id) do
    ~H"""
    """
  end

  def featurebase_sdk(%{current_scope: %{user: user}, app_id: app_id} = assigns) do
    claims = %{
      name: user.name,
      email: user.email,
      userId: Integer.to_string(user.id),
      createdAt: NaiveDateTime.to_string(user.inserted_at),
      theme: "light",
      language: "en"
    }

    case generate_token(claims) do
      {:ok, jwt} ->
        assigns = %{
          appId: app_id,
          featurebaseJwt: jwt
        }

        ~H"""
        <script>
          !(function(e,t){var a="featurebase-sdk";function n(){if(!t.getElementById(a)){var e=t.createElement("script");(e.id=a),(e.src="https://do.featurebase.app/js/sdk.js"),t.getElementsByTagName("script")[0].parentNode.insertBefore(e,t.getElementsByTagName("script")[0])}};"function"!=typeof e.Featurebase&&(e.Featurebase=function(){(e.Featurebase.q=e.Featurebase.q||[]).push(arguments)}),"complete"===t.readyState||"interactive"===t.readyState?n():t.addEventListener("DOMContentLoaded",n)})(window,document);
        </script>

        <script>
          Featurebase("boot", {
            appId: "<%= @appId %>",
            featurebaseJwt: "<%= @featurebaseJwt %>"
          });
        </script>
        """

      _ ->
        ~H"""
        """
    end
  end

  # An HS256 JWT carrying just `claims`, which is all Featurebase asks for.
  defp generate_token(claims) do
    case Application.get_env(:nerves_hub, :featurebase_signing_token) do
      key when is_binary(key) and key != "" ->
        signing_input = base64url(JSON.encode!(%{alg: "HS256", typ: "JWT"})) <> "." <> base64url(JSON.encode!(claims))
        signature = base64url(:crypto.mac(:hmac, :sha256, key, signing_input))

        {:ok, signing_input <> "." <> signature}

      _ ->
        :error
    end
  end

  defp base64url(data), do: Base.url_encode64(data, padding: false)
end
