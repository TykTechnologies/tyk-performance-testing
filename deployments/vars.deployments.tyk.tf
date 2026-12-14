variable "tyk_enabled" {
  type        = bool
  default     = true
  description = "Enable Tyk services."
}

variable "tyk_version" {
  type        = string
  default     = "v5.7"
  description = "Tyk Gateway version."
}

variable "tyk_license" {
  type        = string
  description = "Tyk self-managed license."
}

variable "tyk_deployment_type" {
  type        = string
  default     = "Deployment"
  description = "Tyk Gateway deployment type."
}

variable "tyk_service_type" {
  type        = string
  default     = "LoadBalancer"
  description = "Tyk Gateway service type. LoadBalancer is required when using externalTrafficPolicy: Local."
}

variable "tyk_go_gc" {
  type        = number
  default     = 1600
  description = "Target percentage for garbage collection execution in Go."
}

variable "tyk_go_max_procs" {
  type        = number
  default     = 0
  description = "GOMAXPROCS of the Gateway: how many OS threads run Go code at once. 0 (the default) sets it to the Gateway CPU limit, rounded up, or leaves it unset when there is no limit. A value above the CPU limit makes the Gateway hit CFS throttling, which adds tens of milliseconds to the latency tail."
}

variable "tyk_profiler_enabled" {
  type        = bool
  default     = false
  description = "Enables profiling on the Tyk Gateway."
}
