# --- Cola SQS ---

resource "aws_sqs_queue" "safedoc_queue" {
  name                       = "safedoc-document-queue"
  delay_seconds              = 0
  message_retention_seconds  = 86400
  receive_wait_time_seconds  = 10
  visibility_timeout_seconds = 181

  tags = { Name = "SafeDoc-Queue" }
}

# --- Política de acceso: Permite a S3 escribir en la cola ---

data "aws_iam_policy_document" "sqs_policy" {
  statement {
    effect = "Allow"
    principals {
      type        = "Service"
      identifiers = ["s3.amazonaws.com"]
    }
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.safedoc_queue.arn]

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = [aws_s3_bucket.safedoc_storage.arn]
    }
  }
}

resource "aws_sqs_queue_policy" "safedoc_queue_policy" {
  queue_url = aws_sqs_queue.safedoc_queue.id
  policy    = data.aws_iam_policy_document.sqs_policy.json
}
