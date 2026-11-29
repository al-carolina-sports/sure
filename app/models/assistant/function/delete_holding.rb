# frozen_string_literal: true

# Removes one security's position from a manual investment account: every trade
# in that security, and the holding snapshots built from them. This is the
# holdings page's delete, limited to manual accounts so a provider cannot
# recreate the position on the next sync. The security itself, and any
# household classification of it, are left in place.
class Assistant::Function::DeleteHolding < Assistant::Function
  include Assistant::Function::InvestmentSupport

  class << self
    def name
      "delete_holding"
    end

    def description
      <<~INSTRUCTIONS
        Removes a holding from a manual investment account or manual crypto
        exchange, including every trade in that security on the account. The
        account's other securities are left alone. Holdings and the account
        balance are recalculated before this returns.

        To set the share count to a number, including zero, without erasing
        history, use reconcile_holding instead. This delete is permanent.

        Identify the security with ticker, security_id, or holding_id. The
        security record and any household classification of it are not deleted.
        Linked accounts are rejected. Pass dry_run to see how many trades would
        be removed.

        ```
        delete_holding({
          account_id: "abc123-...",
          ticker: "ANT"
        })
        ```
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: %w[account_id],
      properties: {
        account_id: {
          type: "string",
          description: "Manual investment account or crypto exchange ID from get_accounts. The user must own it or have full control."
        },
        ticker: {
          type: "string",
          description: "Ticker of the position to remove. Required unless security_id or holding_id is passed."
        },
        security_id: {
          type: "string",
          description: "Security ID of the position to remove."
        },
        holding_id: {
          type: "string",
          description: "A holding ID on this account. Removes that security's position and its trades."
        },
        exchange_operating_mic: {
          type: "string",
          description: "Optional exchange operating MIC, when the ticker is listed on more than one."
        },
        dry_run: {
          type: "boolean",
          description: "Count the trades that would be removed without deleting them. Defaults to false."
        }
      }
    )
  end

  def call(params = {})
    account = find_writable_account(params["account_id"])
    rejection = require_trade_account(account) || require_manual_account(account)
    return rejection if rejection

    security, = resolve_security(params, account: account, create: false)
    return security if failure?(security)
    return error("security_not_found", "No security matching that ticker was found.") unless security

    trades = trades_for(account, security)
    return error("holding_not_found", "No holding or trades for #{security.ticker} on #{account.name}.") if trades.none? && !account.holdings.exists?(security: security)

    if dry_run?(params)
      return {
        success: true,
        dry_run: true,
        ticker: security.ticker,
        security_id: security.id,
        trades: trades.count,
        account: serialize_account(account),
        message: "Dry run only. #{trades.count} #{'trade'.pluralize(trades.count)} would be removed."
      }
    end

    removed = 0
    account.with_lock do
      scope = trades_for(account, security)
      removed = scope.count
      scope.destroy_all
      account.holdings.where(security: security, account_provider_id: nil).delete_all
    end

    warning = materialize_now!(account)
    warning = [ warning, enqueue_sync!(account) ].compact.join(" ").presence

    response = {
      success: true,
      deleted: true,
      ticker: security.ticker,
      security_id: security.id,
      trades_removed: removed,
      holding: serialize_holding(current_holding_for(account, security)),
      account: serialize_account(account),
      message: "Removed #{security.ticker} from #{account.name} (#{removed} #{'trade'.pluralize(removed)})."
    }
    append_warning(response, warning)
  end

  private
    def trades_for(account, security)
      account.entries.where(entryable: account.trades.where(security: security))
    end
end
