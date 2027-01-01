mock_provider "aws" {}

variables {
  account_id = "123456789012"
  region     = "ap-south-1"
  bucket     = "zon-qualification-state-example"
}

run "state_bucket_protection" {
  command = plan
  assert {
    condition     = !aws_s3_bucket.state.force_destroy && aws_s3_bucket_versioning.state.versioning_configuration[0].status == "Enabled" && aws_s3_bucket_public_access_block.state.block_public_policy
    error_message = "State bucket must be private, versioned and retained."
  }
}
