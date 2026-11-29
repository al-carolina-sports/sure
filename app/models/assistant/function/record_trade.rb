# frozen_string_literal: true

# Records one investment activity through Trade::CreateForm, the same path the
# holdings UI and the trades API use. Unknown tickers are resolved or created
# as offline securities (a private name such as Anthropic can be stored when
# the security has none yet). Share count and account value are then rebuilt
# from the trade, for a manual account, before this returns.
class Assistant::Function::RecordTrade < Assistant::Function
  include Assistant::Function::InvestmentSupport

  TYPES = (QUANTITY_TRADE_TYPES + %w[dividend]).freeze

  class << self
    def name
      "record_trade"
    end

    def description
      <<~INSTRUCTIONS
        Records one activity on an investment account or a crypto exchange the
        user can write to (owner or full control): a buy, sell, dividend
        reinvestment, cash dividend, or a share transfer in or out (sweep_in /
        sweep_out).

        Pass an absolute quantity and price. The tool applies Sure's sign
        convention itself: a buy spends cash and adds shares, a sell does the
        opposite. `type` is one of buy, sell, reinvestment, dividend, sweep_in,
        sweep_out. A dividend takes `amount` instead of quantity and price.

        Identify the security with `ticker` (a symbol, or the "TICKER|MIC"
        combobox id) or `security_id`. A ticker that is not in Sure yet is
        looked up and, when nothing matches, created as an offline security so
        a private or newly listed name can be held. Pass `security_name` to
        fill a blank name, for example ticker "ANT" and security_name
        "Anthropic PBC Cl A". An existing name is left as it is. This does not
        change a household's security classification or an account's allocation
        category.

        On a manual account the holding and the account balance are
        recalculated before this returns, then a sync is queued so the open
        page refreshes. On a linked account the trade is saved and marked as
        edited so a provider sync will not overwrite it; the provider may still
        import the same activity itself. On a self-hosted install, the price of
        a private security only this household holds is also stored as its close.

        Pass `external_id` (and optionally `source`, default "mcp") to make a
        retry return the original trade. Pass dry_run to validate without
        writing.

        ```
        record_trade({
          account_id: "abc123-...",
          type: "buy",
          date: "2026-11-28",
          ticker: "ANT",
          security_name: "Anthropic PBC Cl A",
          qty: 100,
          price: 25.5,
          currency: "USD",
          notes: "Schwab CSV row 14"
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
      required: %w[account_id type date],
      properties: {
        account_id: {
          type: "string",
          description: "Account ID from get_accounts. Must be an investment account or crypto exchange the user owns or has full control of."
        },
        type: {
          type: "string",
          enum: TYPES,
          description: "buy, sell, reinvestment (dividend reinvestment), dividend (cash), sweep_in, or sweep_out."
        },
        date: {
          type: "string",
          description: "Trade date (YYYY-MM-DD). Not in the future."
        },
        ticker: {
          type: "string",
          description: "Ticker symbol, or TICKER|EXCHANGE from a security search. Required unless security_id is passed. Created offline when Sure has no match."
        },
        security_id: {
          type: "string",
          description: "Existing security ID. Use this instead of ticker when you already have one."
        },
        security_name: {
          type: "string",
          description: "Display name stored only when the security has none, such as \"Anthropic PBC Cl A\" for ticker ANT."
        },
        exchange_operating_mic: {
          type: "string",
          description: "Optional exchange operating MIC (for example XNAS). Ignored when ticker already includes one."
        },
        qty: {
          type: "number",
          description: "Absolute share quantity. Required for buy, sell, reinvestment, sweep_in, and sweep_out. Must be positive and, for a sale, no more than the shares held that day."
        },
        price: {
          type: "number",
          description: "Price per share in `currency`. Required for buy, sell, reinvestment, sweep_in, and sweep_out."
        },
        amount: {
          type: "number",
          description: "Cash dividend amount. Required for dividend. Stored as cash coming in."
        },
        fee: {
          type: "number",
          description: "Commission, zero when omitted. Added to the cash cost of a buy and subtracted from the proceeds of a sale."
        },
        currency: {
          type: "string",
          description: "ISO 4217 code. Defaults to the account currency."
        },
        notes: {
          type: "string",
          description: "Optional note stored on the trade."
        },
        external_id: {
          type: "string",
          description: "Optional stable id from the source file. A repeat call with the same account, source, and external_id returns the existing trade."
        },
        source: {
          type: "string",
          description: "Optional provenance label paired with external_id. Defaults to \"mcp\"."
        },
        dry_run: {
          type: "boolean",
          description: "Validate and describe the trade without writing it. Defaults to false."
        }
      }
    )
  end

  def call(params = {})
    account = find_writable_account(params["account_id"])
    rejection = require_trade_account(account)
    return rejection if rejection

    type = params["type"].to_s.downcase.strip
    return error("invalid_type", "type must be one of: #{TYPES.join(', ')}.") unless TYPES.include?(type)

    date = parse_iso_date(params["date"])
    return error("invalid_date", "date must be YYYY-MM-DD and cannot be in the future.") unless date
    return error("invalid_date", "date cannot be in the future.") if date > Date.current

    currency = resolve_currency(account, params["currency"])
    return currency if failure?(currency)

    fee = parse_fee(params["fee"])
    return fee if failure?(fee)

    figures = trade_figures(type, params)
    return figures if failure?(figures)

    if dry_run?(params)
      return dry_run_result(account, params, type, date, currency, fee, figures)
    end

    resolved = nil
    account.with_lock do
      existing = existing_idempotent_entry(account, params)
      if existing
        resolved = existing_result(existing)
        next
      end

      security, created = resolve_security(params, account: account, create: true)
      if failure?(security)
        resolved = security
        next
      end

      if SELL_TRADE_TYPES.include?(type)
        held = quantity_held(account, security, date)
        if figures[:qty] > held
          resolved = error(
            "insufficient_quantity",
            "#{account.name} holds #{format_quantity(held)} shares of #{security.ticker} on #{date.iso8601}. " \
            "Selling #{format_quantity(figures[:qty])} would take the position negative. Use reconcile_holding to set the share count you want."
          )
          next
        end
      end

      entry = book_trade(
        account: account, type: type, date: date, security: security, currency: currency,
        qty: figures[:qty], price: figures[:price], amount: figures[:amount], fee: fee,
        notes: params["notes"], external_id: params["external_id"], source: params["source"]
      )
      unless entry&.persisted?
        resolved = error("validation_failed", entry&.errors&.full_messages&.join("; ").presence || "The trade could not be recorded.")
        next
      end

      entry.mark_user_modified!
      resolved = { entry: entry, security: security, created: created }
    end

    # Errors and idempotent hits are already responses. A booked trade still
    # needs its holding and balance rebuilt.
    return resolved if resolved.key?(:success)

    finish_trade(account, resolved[:entry], resolved[:security], resolved[:created], type, figures[:price], currency)
  end

  private
    def trade_figures(type, params)
      if type == "dividend"
        amount = parse_decimal(params["amount"])
        return error("invalid_amount", "amount must be a positive number for a dividend.") unless amount&.positive?

        return { amount: amount }
      end

      qty = parse_decimal(params["qty"])
      price = parse_decimal(params["price"])
      return error("invalid_quantity", "qty must be a positive number.") unless qty&.positive?
      return error("invalid_price", "price must be a positive number.") unless price&.positive?

      { qty: qty, price: price }
    end

    def parse_fee(value)
      return 0 if value.nil? || value.to_s.strip.empty?

      fee = parse_decimal(value)
      return error("invalid_fee", "fee must be zero or a positive number.") unless fee && fee >= 0

      fee
    end

    def dry_run_result(account, params, type, date, currency, fee, figures)
      security, _created = resolve_security(params, account: account, create: false)
      return security if failure?(security)

      {
        success: true,
        dry_run: true,
        account: serialize_account(account),
        type: type,
        date: date.iso8601,
        currency: currency,
        qty: figures[:qty] && decimal_to_s(figures[:qty]),
        price: figures[:price] && decimal_to_s(figures[:price]),
        amount: figures[:amount] && decimal_to_s(figures[:amount]),
        fee: decimal_to_s(fee),
        security_will_be_created: security.nil?,
        security: security && serialize_security(security, created: false),
        message: "Dry run only. No trade was recorded."
      }
    end

    def existing_result(entry)
      return error("idempotency_conflict", "external_id already belongs to an entry that is not a trade.") unless entry.entryable_type == "Trade"

      {
        success: true,
        created: false,
        trade: serialize_trade(entry),
        message: "Trade already exists for this external_id; returned the existing one."
      }
    end

    def finish_trade(account, entry, security, created, type, price, currency)
      price_result = nil
      if price&.positive?
        price_result = remember_price!(security, account, entry.date, price, currency)
      end

      warnings = []
      warnings << materialize_now!(account)
      warnings << enqueue_sync!(account)
      if account.linked?
        warnings << "#{account.name} is linked to a provider. The trade is marked as edited so a sync will not overwrite it. The provider may also import this activity."
      end
      warnings << "The close was not stored (#{price_result[:reason]})." if price_result && price_result[:reason].present?

      holding = current_holding_for(account, security) unless account.linked?
      response = {
        success: true,
        created: true,
        trade: serialize_trade(entry),
        security: serialize_security(security, created: created),
        holding: serialize_holding(holding),
        account: serialize_account(account),
        message: recorded_message(entry, type, holding)
      }
      warnings.compact_blank.each { |warning| response = append_warning(response, warning) }
      response
    end

    def recorded_message(entry, type, holding)
      trade = entry.entryable
      detail = if type == "dividend"
        "a #{trade.investment_activity_label.downcase} of #{entry.amount.abs} #{entry.currency} from #{trade.security.ticker}"
      else
        "a #{trade.investment_activity_label.downcase} of #{format_quantity(trade.qty.abs)} shares of #{trade.security.ticker} at #{decimal_to_s(trade.price)} #{entry.currency}"
      end
      message = "Recorded #{detail} on #{entry.account.name}."
      return message unless holding

      "#{message} The account now holds #{format_quantity(holding.qty)} shares worth #{decimal_to_s(holding.amount)} #{holding.currency}."
    end
end
