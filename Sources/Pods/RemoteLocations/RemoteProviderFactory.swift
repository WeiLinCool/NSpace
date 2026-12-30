enum RemoteProviderFactory {
    static func make(_ kind: RemoteKind) -> any RemoteProvider {
        switch kind {
        case .ftp: FTPProvider()
        case .sftp: SFTPProvider()
        case .s3: S3Provider()
        case .webDAV: WebDAVProvider()
        case .cloudDrive: CloudDriveProvider()
        }
    }
}
