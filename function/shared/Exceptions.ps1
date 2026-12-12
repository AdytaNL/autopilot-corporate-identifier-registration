class ValidationException : System.Exception {
    ValidationException([string]$message) : base($message) {}
}

class ReplayException : System.Exception {
    ReplayException([string]$message) : base($message) {}
}

class InfrastructureException : System.Exception {
    InfrastructureException([string]$message) : base($message) {}
}
