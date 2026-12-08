require "net/http"
require "json"

class LunchMoneyClient
  TRANSACTIONS_URL = "https://api.lunchmoney.dev/v2/transactions"

  def create_transaction(transaction)
    uri = URI(TRANSACTIONS_URL)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = true

    request = Net::HTTP::Post.new(uri)
    request["Authorization"] = "Bearer #{LUNCH_MONEY_CONFIG[:access_token]}"
    request["Content-Type"] = "application/json"
    request.body = JSON.generate(transactions: [transaction], apply_rules: true)

    response = http.request(request)
    unless response.code == "201"
      raise "Lunch Money HTTP #{response.code}: #{response.body}"
    end

    confirm_transaction(response.body, transaction)
  end

  private

  def confirm_transaction(body, transaction)
    account_id = transaction.fetch(:manual_account_id)
    external_id = transaction.fetch(:external_id)
    receipt = JSON.parse(body.to_s, symbolize_names: true)

    case receipt
    in {transactions: [{id: Integer => id, manual_account_id: Integer => confirmed_account_id, external_id: ^external_id}],
        skipped_duplicates: [], **nil} if id.positive? && confirmed_account_id == account_id
      true
    in {transactions: [], skipped_duplicates: [
      {reason: "duplicate_external_id", request_transactions_index: Integer => index, existing_transaction_id: Integer => id,
       request_transaction: {manual_account_id: Integer => confirmed_account_id, external_id: ^external_id}}
    ], **nil} if id.positive? && index.zero? && confirmed_account_id == account_id
      true
    else
      raise "Lunch Money HTTP 201: response does not confirm the sent transaction"
    end
  rescue JSON::ParserError
    raise "Lunch Money HTTP 201: invalid JSON response"
  end
end
