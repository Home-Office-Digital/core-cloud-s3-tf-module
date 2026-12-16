resource "aws_kms_key" "s3" {
  description             = "KMS key for S3 bucket encryption"
  deletion_window_in_days = 7
  enable_key_rotation     = true

  tags = local.common_tags
}

data "aws_iam_policy_document" "bucket_kms_policy_base" {
  statement {
    sid    = "EnableIAMUserPermissions"
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${var.account_id}:root"]
    }

    actions = ["kms:*"]
    # resources = ["*"] refers to this key itself, which is the only correct form
    # for a KMS key policy. Constrain the statement to principals in the owning
    # account so key administration cannot be delegated outside it (also satisfies
    # CKV_AWS_356, which requires a constraining condition on wildcard-resource
    # statements).
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:PrincipalAccount"
      values   = [var.account_id]
    }
  }
}

data "aws_iam_policy_document" "bucket_kms_policy_external_replication" {
  count = length(var.external_replication_role_arns) > 0 ? 1 : 0

  # Use source account root principals constrained by aws:PrincipalArn so destination
  # policies can be applied before the source replication role exists, while still
  # only allowing the intended deterministic role/session ARNs.
  statement {
    sid    = "AllowExternalReplicationRoles"
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = local.external_replication_account_root_arns
    }

    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:ReEncrypt*",
      "kms:GenerateDataKey*",
      "kms:DescribeKey",
    ]

    condition {
      test     = "ArnLike"
      variable = "aws:PrincipalArn"
      values   = local.external_replication_principal_arn_patterns
    }

    resources = ["*"]
  }
}

data "aws_iam_policy_document" "bucket_kms_policy_report_writers" {
  count = length(var.report_writer_role_arns) > 0 ? 1 : 0

  # Use account root principals constrained by aws:PrincipalArn so destination
  # policies can be applied before source roles exist.
  statement {
    sid    = "AllowReportWriterRoles"
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = local.report_writer_account_root_arns
    }

    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:ReEncrypt*",
      "kms:GenerateDataKey*",
      "kms:DescribeKey",
    ]

    condition {
      test     = "ArnLike"
      variable = "aws:PrincipalArn"
      values   = local.report_writer_principal_arn_patterns
    }

    resources = ["*"]
  }
}

data "aws_iam_policy_document" "bucket_kms_policy_datasync" {
  count = length(var.datasync_role_arns) > 0 ? 1 : 0

  # Use wildcard principal constrained by account and aws:PrincipalArn so
  # policies can be applied before DataSync roles exist while granting
  # direct key usage to matching role/session principals.
  statement {
    sid    = "AllowDataSyncRoles"
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = ["*"]
    }

    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:ReEncrypt*",
      "kms:GenerateDataKey*",
      "kms:DescribeKey",
    ]

    condition {
      test     = "StringEquals"
      variable = "aws:PrincipalAccount"
      values   = distinct([for arn in var.datasync_role_arns : split(":", arn)[4]])
    }

    condition {
      test     = "ArnLike"
      variable = "aws:PrincipalArn"
      values   = local.datasync_principal_arn_patterns
    }

    resources = ["*"]
  }
}

data "aws_iam_policy_document" "bucket_kms_policy_combined" {
  source_policy_documents = concat(
    [data.aws_iam_policy_document.bucket_kms_policy_base.json],
    length(var.external_replication_role_arns) > 0 ? [data.aws_iam_policy_document.bucket_kms_policy_external_replication[0].json] : [],
    length(var.report_writer_role_arns) > 0 ? [data.aws_iam_policy_document.bucket_kms_policy_report_writers[0].json] : [],
    length(var.datasync_role_arns) > 0 ? [data.aws_iam_policy_document.bucket_kms_policy_datasync[0].json] : []
  )
}

resource "aws_kms_key_policy" "bucket_kms_policy" {
  key_id = aws_kms_key.s3.id
  policy = data.aws_iam_policy_document.bucket_kms_policy_combined.json
}

resource "aws_kms_alias" "s3" {
  name          = "alias/${var.kms_alias}"
  target_key_id = aws_kms_key.s3.id
}

resource "aws_sns_topic" "event_topic" {
  count = var.enable_sns_notifications ? 1 : 0

  name              = "${var.project_name}-${var.bucket_name}-${var.environment}-topic"
  kms_master_key_id = "alias/aws/sns"
  tags              = local.common_tags

  policy = <<POLICY
{
    "Version":"2012-10-17",
    "Statement":[{
        "Effect": "Allow",
        "Principal": { "Service": "s3.amazonaws.com" },
        "Action": "SNS:Publish",
        "Resource": "arn:aws:sns:${var.region}:${var.account_id}:${var.project_name}-${var.bucket_name}-${var.environment}-topic",
        "Condition":{
          "StringEquals":{"aws:SourceAccount":"${var.account_id}"},
          "ArnLike":{"aws:SourceArn":"${aws_s3_bucket.this.arn}"}
        }      
    }]
}
POLICY
}

resource "aws_sns_topic_subscription" "topic-email-subscription" {
  count = var.enable_sns_notifications ? 1 : 0

  topic_arn = aws_sns_topic.event_topic[0].arn
  protocol  = "email"
  endpoint  = var.email_address

  # A precondition rather than a variable validation, because cross-variable
  # validation needs Terraform 1.9 and the module still supports 1.7.
  lifecycle {
    precondition {
      condition     = trimspace(var.email_address) != ""
      error_message = "email_address must be set when enable_sns_notifications is true."
    }
  }
}

resource "aws_s3_bucket" "this" {
  bucket = "${var.project_name}-${var.bucket_name}-${var.environment}"
  tags   = local.common_tags
}

# Keep existing topics and confirmed email subscriptions in place for consumers
# upgrading from before enable_sns_notifications existed.
moved {
  from = aws_sns_topic.event_topic
  to   = aws_sns_topic.event_topic[0]
}

moved {
  from = aws_sns_topic_subscription.topic-email-subscription
  to   = aws_sns_topic_subscription.topic-email-subscription[0]
}

resource "aws_s3_bucket_ownership_controls" "bucket_ownership" {
  bucket = aws_s3_bucket.this.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "this" {
  bucket = aws_s3_bucket.this.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "this" {
  bucket = aws_s3_bucket.this.id
  versioning_configuration {
    status     = var.enable_versioning ? "Enabled" : "Suspended"
    mfa_delete = var.mfa_delete
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "this" {
  bucket = aws_s3_bucket.this.id

  rule {
    apply_server_side_encryption_by_default {
      kms_master_key_id = var.encryption_type == "aws:kms" ? aws_kms_key.s3.arn : null
      sse_algorithm     = var.encryption_type
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_notification" "bucket_notification" {
  bucket = aws_s3_bucket.this.id
  # With SNS disabled, fall back to EventBridge delivery so the bucket still has
  # an event notification destination (Checkov CKV2_AWS_62) rather than
  # suppressing the check.
  eventbridge = var.enable_malware_protection || !var.enable_sns_notifications

  dynamic "topic" {
    for_each = aws_sns_topic.event_topic
    content {
      topic_arn = topic.value.arn
      events    = ["s3:ObjectCreated:*"]
    }
  }
}

module "lifecycle_primary" {
  source                                         = "./modules/s3_bucket_lifecycle_configuration"
  bucket_id                                      = aws_s3_bucket.this.id
  rules                                          = var.lifecycle_primary_rules
  default_abort_incomplete_multipart_upload_days = var.default_abort_incomplete_multipart_upload_days
}

module "lifecycle_replica" {
  count                                          = var.enable_replica_bucket ? 1 : 0
  source                                         = "./modules/s3_bucket_lifecycle_configuration"
  bucket_id                                      = aws_s3_bucket.s3_replica[0].id
  rules                                          = var.lifecycle_replica_rules
  default_abort_incomplete_multipart_upload_days = var.default_abort_incomplete_multipart_upload_days
}

module "lifecycle_logs" {
  count                                          = var.enable_logs_bucket ? 1 : 0
  source                                         = "./modules/s3_bucket_lifecycle_configuration"
  bucket_id                                      = aws_s3_bucket.logs[0].id
  rules                                          = var.lifecycle_logs_rules
  default_abort_incomplete_multipart_upload_days = var.default_abort_incomplete_multipart_upload_days
}

data "aws_iam_policy_document" "cc_assume_role" {
  statement {
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["s3.amazonaws.com"]
    }

    actions = ["sts:AssumeRole"]
  }
}

resource "aws_iam_role" "cc_s3_replication_role" {
  count = var.enable_replica_bucket ? 1 : 0

  name               = "${var.project_name}-${var.bucket_name}-${var.environment}-replica-role"
  assume_role_policy = data.aws_iam_policy_document.cc_assume_role.json
  tags               = local.common_tags
}

data "aws_iam_policy_document" "cc_s3_replication" {
  count = var.enable_replica_bucket ? 1 : 0

  statement {
    effect = "Allow"

    actions = [
      "s3:GetReplicationConfiguration",
      "s3:ListBucket",
    ]
    resources = [aws_s3_bucket.this.arn]
  }
  statement {
    effect = "Allow"

    actions = [
      "s3:GetObjectVersionForReplication",
      "s3:GetObjectVersionAcl",
      "s3:GetObjectVersionTagging",
    ]

    resources = ["${aws_s3_bucket.this.arn}/*"]
  }

  statement {
    effect = "Allow"

    actions = [
      "s3:ReplicateObject",
      "s3:ReplicateDelete",
      "s3:ReplicateTags",
    ]

    resources = ["${aws_s3_bucket.s3_replica[0].arn}/*"]
  }
}

resource "aws_iam_policy" "s3_replication" {
  count = var.enable_replica_bucket ? 1 : 0

  name   = "${var.project_name}-${var.bucket_name}-${var.environment}-replica-policy"
  policy = data.aws_iam_policy_document.cc_s3_replication[0].json
  tags   = local.common_tags
}

resource "aws_iam_role_policy_attachment" "s3_replication" {
  count = var.enable_replica_bucket ? 1 : 0

  role       = aws_iam_role.cc_s3_replication_role[0].name
  policy_arn = aws_iam_policy.s3_replication[0].arn
}

resource "aws_s3_bucket" "s3_replica" {
  count  = var.enable_replica_bucket ? 1 : 0
  bucket = "${var.project_name}-${var.bucket_name}-${var.environment}-replica"
  tags   = local.common_tags
}

resource "aws_s3_bucket_public_access_block" "replica" {
  count  = var.enable_replica_bucket ? 1 : 0
  bucket = aws_s3_bucket.s3_replica[0].id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "s3_replica_versioning" {
  count  = var.enable_replica_bucket ? 1 : 0
  bucket = aws_s3_bucket.s3_replica[0].id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "replica" {
  count  = var.enable_replica_bucket ? 1 : 0
  bucket = aws_s3_bucket.s3_replica[0].id

  rule {
    apply_server_side_encryption_by_default {
      kms_master_key_id = var.encryption_type == "aws:kms" ? aws_kms_key.s3.arn : null
      sse_algorithm     = var.encryption_type
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_replication_configuration" "cc_bucket_replication_rule" {
  count = var.enable_replica_bucket ? 1 : 0

  depends_on = [
    aws_s3_bucket_versioning.this,
    aws_s3_bucket_versioning.s3_replica_versioning[0],
  ]
  bucket = aws_s3_bucket.this.id
  role   = aws_iam_role.cc_s3_replication_role[0].arn
  rule {
    id = var.replication_rule
    filter {}
    destination {
      bucket        = aws_s3_bucket.s3_replica[0].arn
      storage_class = "STANDARD_IA"

      metrics {
        status = "Enabled"
      }
    }
    delete_marker_replication {
      status = "Enabled"
    }
    status = "Enabled"
  }
}

data "aws_iam_policy_document" "cc_assume_role_malware_protection" {
  count = var.enable_malware_protection ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["malware-protection-plan.guardduty.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "cc_s3_malware_protection" {
  count = var.enable_malware_protection ? 1 : 0

  name               = "${var.project_name}-${var.bucket_name}-${var.environment}-malware-role"
  assume_role_policy = data.aws_iam_policy_document.cc_assume_role_malware_protection[0].json
  tags               = local.common_tags
}

data "aws_iam_policy_document" "cc_s3_malware_protection" {
  count = var.enable_malware_protection ? 1 : 0

  statement {
    sid    = "AllowManagedRuleToSendS3EventsToGuardDuty"
    effect = "Allow"
    actions = [
      "events:PutRule",
      "events:DeleteRule",
      "events:PutTargets",
      "events:RemoveTargets",
    ]
    resources = [
      "arn:aws:events:${var.region}:${var.account_id}:rule/DO-NOT-DELETE-AmazonGuardDutyMalwareProtectionS3*",
    ]

    condition {
      test     = "StringLike"
      variable = "events:ManagedBy"
      values   = ["malware-protection-plan.guardduty.amazonaws.com"]
    }
  }

  statement {
    sid    = "AllowGuardDutyToMonitorEventBridgeManagedRule"
    effect = "Allow"
    actions = [
      "events:DescribeRule",
      "events:ListTargetsByRule",
    ]
    resources = [
      "arn:aws:events:${var.region}:${var.account_id}:rule/DO-NOT-DELETE-AmazonGuardDutyMalwareProtectionS3*",
    ]
  }

  statement {
    sid    = "AllowPostScanTag"
    effect = "Allow"
    actions = [
      "s3:PutObjectTagging",
      "s3:GetObjectTagging",
      "s3:PutObjectVersionTagging",
      "s3:GetObjectVersionTagging",
    ]
    resources = [
      "${aws_s3_bucket.this.arn}/*",
    ]
  }

  statement {
    sid    = "AllowEnableS3EventBridgeEvents"
    effect = "Allow"
    actions = [
      "s3:PutBucketNotification",
      "s3:GetBucketNotification",
    ]
    resources = [
      aws_s3_bucket.this.arn,
    ]
  }

  statement {
    sid    = "AllowPutValidationObject"
    effect = "Allow"
    actions = [
      "s3:PutObject",
    ]
    resources = [
      "${aws_s3_bucket.this.arn}/malware-protection-resource-validation-object",
    ]
  }

  statement {
    sid    = "AllowCheckBucketOwnership"
    effect = "Allow"
    actions = [
      "s3:ListBucket",
    ]
    resources = [
      aws_s3_bucket.this.arn,
    ]
  }

  statement {
    sid    = "AllowMalwareScan"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:GetObjectVersion",
    ]
    resources = [
      "${aws_s3_bucket.this.arn}/*",
    ]
  }

  statement {
    sid    = "AllowKMSForValidationAndScan"
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:GenerateDataKey",
    ]
    resources = [
      aws_kms_key.s3.arn,
    ]
  }
}

resource "aws_iam_policy" "cc_s3_malware_protection" {
  count = var.enable_malware_protection ? 1 : 0

  name   = "${var.project_name}-${var.bucket_name}-${var.environment}-malware-policy"
  policy = data.aws_iam_policy_document.cc_s3_malware_protection[0].json
  tags   = local.common_tags
}

resource "aws_iam_role_policy_attachment" "cc_s3_malware_protection" {
  count = var.enable_malware_protection ? 1 : 0

  role       = aws_iam_role.cc_s3_malware_protection[0].name
  policy_arn = aws_iam_policy.cc_s3_malware_protection[0].arn
}

resource "aws_guardduty_malware_protection_plan" "cc_s3" {
  count = var.enable_malware_protection ? 1 : 0

  role = aws_iam_role.cc_s3_malware_protection[0].arn

  protected_resource {
    s3_bucket {
      bucket_name = aws_s3_bucket.this.id
    }
  }

  actions {
    tagging {
      status = "ENABLED"
    }
  }

  tags = local.common_tags
}

resource "aws_s3_bucket" "logs" {
  count  = var.enable_logs_bucket ? 1 : 0
  bucket = "${var.project_name}-${var.bucket_name}-${var.environment}-logs"
  tags   = local.common_tags
}

resource "aws_s3_bucket_server_side_encryption_configuration" "logs" {
  count  = var.enable_logs_bucket ? 1 : 0
  bucket = aws_s3_bucket.logs[0].id

  rule {
    apply_server_side_encryption_by_default {
      kms_master_key_id = var.encryption_type == "aws:kms" ? aws_kms_key.s3.arn : null
      sse_algorithm     = var.encryption_type
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_versioning" "s3_logs_versioning" {
  count  = var.enable_logs_bucket ? 1 : 0
  bucket = aws_s3_bucket.logs[0].id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_public_access_block" "logs" {
  count  = var.enable_logs_bucket ? 1 : 0
  bucket = aws_s3_bucket.logs[0].id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

data "aws_iam_policy_document" "cc_logging_bucket_policy" {
  count = var.enable_logs_bucket ? 1 : 0

  statement {
    principals {
      identifiers = ["logging.s3.amazonaws.com"]
      type        = "Service"
    }
    actions   = ["s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.logs[0].arn}/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [var.account_id]
    }
  }
}

resource "aws_s3_bucket_policy" "logging" {
  count  = var.enable_logs_bucket ? 1 : 0
  bucket = aws_s3_bucket.logs[0].bucket
  policy = data.aws_iam_policy_document.cc_logs_combined_policy[0].json
}

resource "aws_s3_bucket_logging" "bucket_logging" {
  count         = var.enable_logs_bucket ? 1 : 0
  bucket        = aws_s3_bucket.this.bucket
  target_bucket = aws_s3_bucket.logs[0].bucket
  target_prefix = "log/"
  target_object_key_format {
    partitioned_prefix {
      partition_date_source = "EventTime"
    }
  }
}

data "aws_iam_policy_document" "cc_https_policy" {
  statement {
    principals {
      type        = "AWS"
      identifiers = ["*"]
    }
    effect = "Deny"
    actions = [
      "s3:*"
    ]
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
    resources = [
      "${aws_s3_bucket.this.arn}/*",
    ]
  }
}

data "aws_iam_policy_document" "cc_external_replication_to_primary_bucket" {
  count = length(var.external_replication_role_arns) > 0 ? 1 : 0

  statement {
    sid    = "AllowExternalReplicationToPrimaryBucket"
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = local.external_replication_account_root_arns
    }

    actions = [
      "s3:ObjectOwnerOverrideToBucketOwner",
      "s3:ReplicateObject",
      "s3:ReplicateDelete",
      "s3:ReplicateTags",
    ]

    condition {
      test     = "ArnLike"
      variable = "aws:PrincipalArn"
      values   = local.external_replication_principal_arn_patterns
    }

    resources = [
      "${aws_s3_bucket.this.arn}/*",
    ]
  }
}

data "aws_iam_policy_document" "cc_report_writers_to_primary_bucket" {
  count = length(var.report_writer_role_arns) > 0 ? 1 : 0

  statement {
    sid    = "AllowReportWritersListBucket"
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = local.report_writer_account_root_arns
    }

    actions = [
      "s3:ListBucket",
      "s3:GetBucketLocation",
    ]

    condition {
      test     = "ArnLike"
      variable = "aws:PrincipalArn"
      values   = local.report_writer_principal_arn_patterns
    }

    resources = [
      aws_s3_bucket.this.arn,
    ]
  }

  statement {
    sid    = "AllowReportWritersPutObject"
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = local.report_writer_account_root_arns
    }

    actions = [
      "s3:GetObject",
      "s3:GetObjectVersion",
      "s3:PutObject",
      "s3:PutObjectAcl",
    ]

    condition {
      test     = "ArnLike"
      variable = "aws:PrincipalArn"
      values   = local.report_writer_principal_arn_patterns
    }

    resources = [
      "${aws_s3_bucket.this.arn}/*",
    ]
  }
}

data "aws_iam_policy_document" "cc_datasync_to_primary_bucket" {
  count = length(var.datasync_role_arns) > 0 ? 1 : 0

  statement {
    sid    = "AllowDataSyncListBucket"
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = local.datasync_account_root_arns
    }

    actions = [
      "s3:GetBucketLocation",
      "s3:ListBucket",
      "s3:ListBucketMultipartUploads",
    ]

    condition {
      test     = "ArnLike"
      variable = "aws:PrincipalArn"
      values   = local.datasync_principal_arn_patterns
    }

    resources = [
      aws_s3_bucket.this.arn,
    ]
  }

  statement {
    sid    = "AllowDataSyncObjectOperations"
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = local.datasync_account_root_arns
    }

    actions = [
      "s3:AbortMultipartUpload",
      "s3:DeleteObject",
      "s3:GetObject",
      "s3:GetObjectTagging",
      "s3:GetObjectVersion",
      "s3:GetObjectVersionTagging",
      "s3:ListMultipartUploadParts",
      "s3:PutObject",
      "s3:PutObjectTagging",
    ]

    condition {
      test     = "ArnLike"
      variable = "aws:PrincipalArn"
      values   = local.datasync_principal_arn_patterns
    }

    resources = [
      "${aws_s3_bucket.this.arn}/*",
    ]
  }
}

data "aws_iam_policy_document" "cc_primary_bucket_policy_combined" {
  source_policy_documents = concat(
    [data.aws_iam_policy_document.cc_https_policy.json],
    length(var.external_replication_role_arns) > 0 ? [data.aws_iam_policy_document.cc_external_replication_to_primary_bucket[0].json] : [],
    length(var.report_writer_role_arns) > 0 ? [data.aws_iam_policy_document.cc_report_writers_to_primary_bucket[0].json] : [],
    length(var.datasync_role_arns) > 0 ? [data.aws_iam_policy_document.cc_datasync_to_primary_bucket[0].json] : []
  )
}

resource "aws_s3_bucket_policy" "cc_deny_http" {
  bucket = aws_s3_bucket.this.id
  policy = data.aws_iam_policy_document.cc_primary_bucket_policy_combined.json
}

data "aws_iam_policy_document" "cc_https_policy_replica" {
  count = var.enable_replica_bucket ? 1 : 0

  statement {
    principals {
      type        = "AWS"
      identifiers = ["*"]
    }
    effect = "Deny"
    actions = [
      "s3:*"
    ]
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
    resources = [
      "${aws_s3_bucket.s3_replica[0].arn}/*",
    ]
  }
}

resource "aws_s3_bucket_policy" "cc_deny_http_replica" {
  count  = var.enable_replica_bucket ? 1 : 0
  bucket = aws_s3_bucket.s3_replica[0].id
  policy = data.aws_iam_policy_document.cc_https_policy_replica[0].json
}

data "aws_iam_policy_document" "cc_https_policy_logs" {
  count = var.enable_logs_bucket ? 1 : 0

  statement {
    principals {
      type        = "AWS"
      identifiers = ["*"]
    }
    effect = "Deny"
    actions = [
      "s3:*"
    ]
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
    resources = [
      "${aws_s3_bucket.logs[0].arn}/*",
    ]
  }
}

data "aws_iam_policy_document" "cc_logs_combined_policy" {
  count = var.enable_logs_bucket ? 1 : 0

  source_policy_documents = [
    data.aws_iam_policy_document.cc_logging_bucket_policy[0].json,
    data.aws_iam_policy_document.cc_https_policy_logs[0].json,
  ]
}

locals {
  role_arns_by_access_type = {
    external_replication = var.external_replication_role_arns
    report_writer        = var.report_writer_role_arns
    datasync             = var.datasync_role_arns
  }

  account_root_arns_by_access_type = {
    for access_name, role_arns in local.role_arns_by_access_type :
    access_name => [
      for account_id in distinct([for arn in role_arns : split(":", arn)[4]]) :
      "arn:aws:iam::${account_id}:root"
    ]
  }

  principal_arn_patterns_by_access_type = {
    for access_name, role_arns in local.role_arns_by_access_type :
    access_name => flatten([
      for arn in role_arns : [
        arn,
        "arn:aws:sts::${split(":", arn)[4]}:assumed-role/${element(reverse(split("/", trimprefix(split(":", arn)[5], "role/"))), 0)}/*",
      ]
    ])
  }

  external_replication_account_root_arns      = local.account_root_arns_by_access_type.external_replication
  external_replication_principal_arn_patterns = local.principal_arn_patterns_by_access_type.external_replication
  report_writer_account_root_arns             = local.account_root_arns_by_access_type.report_writer
  report_writer_principal_arn_patterns        = local.principal_arn_patterns_by_access_type.report_writer
  datasync_account_root_arns                  = local.account_root_arns_by_access_type.datasync
  datasync_principal_arn_patterns             = local.principal_arn_patterns_by_access_type.datasync

  common_tags = merge(
    {
      Environment = var.environment
      Project     = var.project_name
      ManagedBy   = "terraform"
    },
    var.tags
  )
}