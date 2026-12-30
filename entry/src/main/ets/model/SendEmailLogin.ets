export interface SendEmailLoginRequest {
  DeviceIdentifier: string;
  Email: string;
  MasterPasswordHash: string;
  SsoEmail2FaSessionToken?: string;
  AuthRequestId?: string;
  AuthRequestAccessCode?: string;
}

export interface ResendNewDeviceOtpRequest {
  Email: string;
  MasterPasswordHash: string;
}
