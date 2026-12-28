import CoreLocation
import Foundation

struct WeatherData: Codable {
    let temperature: Int
    let weatherCode: Int
    let location: String

    static let offline = WeatherData(temperature: 0, weatherCode: -1, location: "LOCAL")

    enum CodingKeys: String, CodingKey {
        case temperature
        case weatherCode = "weather_code"
        case location
    }
}

/// Keeps the dashboard weather up to date and rides out short location and network failures:
/// it falls back to the last known place, keeps showing the last weather, and retries soon.
/// All state is used on the main thread only.
final class WeatherService: NSObject, CLLocationManagerDelegate {
    private struct Place: Codable {
        let latitude: Double
        let longitude: Double
        let name: String
    }

    private struct Report: Codable {
        let weather: WeatherData
        let date: Date
    }

    private static let placeKey = "weather.lastPlace"
    private static let reportKey = "weather.lastReport"

    var onUpdate: ((WeatherData) -> Void)?

    private let manager: CLLocationManager
    private let session: URLSession
    private let defaults: UserDefaults
    private let placeName: (CLLocation, @escaping (String?) -> Void) -> Void
    private let locationTimeout: TimeInterval
    private let retryDelay: TimeInterval
    private let maxReportAge: TimeInterval

    /// Identifies the current refresh, so late answers of an older one are ignored.
    private var attempt = 0
    private var isWaitingForLocation = false
    private var isWaitingForPermission = false
    private var timeoutWorkItem: DispatchWorkItem?
    private var retryWorkItem: DispatchWorkItem?

    init(
        manager: CLLocationManager = CLLocationManager(),
        session: URLSession = .shared,
        defaults: UserDefaults = .standard,
        placeName: @escaping (CLLocation, @escaping (String?) -> Void) -> Void = WeatherService.reverseGeocode,
        locationTimeout: TimeInterval = 7,
        retryDelay: TimeInterval = 30,
        maxReportAge: TimeInterval = 3 * 60 * 60
    ) {
        self.manager = manager
        self.session = session
        self.defaults = defaults
        self.placeName = placeName
        self.locationTimeout = locationTimeout
        self.retryDelay = retryDelay
        self.maxReportAge = maxReportAge
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
    }

    func refresh() {
        stop()
        isWaitingForLocation = true

        if manager.authorizationStatus == .notDetermined {
            isWaitingForPermission = true
            manager.requestWhenInUseAuthorization()
        }
        manager.startUpdatingLocation()

        let timeout = DispatchWorkItem { [weak self] in
            self?.locationUnavailable()
        }
        timeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + locationTimeout, execute: timeout)
    }

    func stop() {
        attempt += 1
        retryWorkItem?.cancel()
        finishLocating()
    }

    // MARK: - Location

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard isWaitingForLocation, let location = locations.last else { return }
        finishLocating()

        let attempt = attempt
        placeName(location) { [weak self] name in
            DispatchQueue.main.async {
                guard let self, attempt == self.attempt else { return }
                let place = Place(
                    latitude: location.coordinate.latitude,
                    longitude: location.coordinate.longitude,
                    name: name ?? "LOCAL"
                )
                self.save(place, forKey: Self.placeKey)
                self.fetchWeather(for: place)
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // "Location unknown" is temporary: Core Location keeps trying, and the timeout ends the wait.
        if (error as? CLError)?.code == .locationUnknown { return }
        locationUnavailable()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .notDetermined:
            break
        case .denied, .restricted:
            isWaitingForPermission = false
            locationUnavailable()
        default:
            guard isWaitingForPermission else { return }
            isWaitingForPermission = false
            refresh()
        }
    }

    private func finishLocating() {
        isWaitingForLocation = false
        timeoutWorkItem?.cancel()
        manager.stopUpdatingLocation()
    }

    private func locationUnavailable() {
        guard isWaitingForLocation else { return }
        finishLocating()

        let status = manager.authorizationStatus
        if status == .denied || status == .restricted {
            defaults.removeObject(forKey: Self.placeKey)
        }

        if let place = load(Place.self, forKey: Self.placeKey) {
            fetchWeather(for: place)
        } else {
            lookUpPlaceByIP()
        }
    }

    private static func reverseGeocode(_ location: CLLocation, completion: @escaping (String?) -> Void) {
        CLGeocoder().reverseGeocodeLocation(location) { placemarks, _ in
            let placemark = placemarks?.first
            completion(placemark?.locality ?? placemark?.subAdministrativeArea ?? placemark?.administrativeArea)
        }
    }

    // MARK: - Network

    private func lookUpPlaceByIP() {
        fetchJSON(URL(string: "https://ipwho.is/")!) { service, json in
            guard let latitude = json?["latitude"] as? Double,
                  let longitude = json?["longitude"] as? Double else {
                service.fail()
                return
            }
            let name = (json?["city"] as? String) ?? (json?["region"] as? String) ?? "LOCAL"
            service.fetchWeather(for: Place(latitude: latitude, longitude: longitude, name: name))
        }
    }

    private func fetchWeather(for place: Place) {
        var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        components.queryItems = [
            URLQueryItem(name: "latitude", value: String(place.latitude)),
            URLQueryItem(name: "longitude", value: String(place.longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,weather_code"),
            URLQueryItem(name: "timezone", value: "auto")
        ]

        fetchJSON(components.url!) { service, json in
            guard let current = json?["current"] as? [String: Any],
                  let temperature = current["temperature_2m"] as? Double,
                  let code = current["weather_code"] as? Int else {
                service.fail()
                return
            }
            let weather = WeatherData(
                temperature: Int(temperature.rounded()),
                weatherCode: code,
                location: place.name.uppercased()
            )
            service.save(Report(weather: weather, date: Date()), forKey: Self.reportKey)
            service.onUpdate?(weather)
        }
    }

    /// Calls back on the main thread, and only while the refresh that asked is still the current one.
    private func fetchJSON(_ url: URL, completion: @escaping (WeatherService, [String: Any]?) -> Void) {
        let attempt = attempt
        let request = URLRequest(url: url, timeoutInterval: 15)
        session.dataTask(with: request) { [weak self] data, _, _ in
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                guard let self, attempt == self.attempt else { return }
                completion(self, json)
            }
        }.resume()
    }

    /// Shows the last weather while it is recent enough, otherwise "Offline", and tries again soon.
    private func fail() {
        if let report = load(Report.self, forKey: Self.reportKey),
           abs(report.date.timeIntervalSinceNow) < maxReportAge {
            onUpdate?(report.weather)
        } else {
            onUpdate?(.offline)
        }

        let retry = DispatchWorkItem { [weak self] in
            self?.refresh()
        }
        retryWorkItem = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay, execute: retry)
    }

    // MARK: - Storage

    private func save<T: Encodable>(_ value: T, forKey key: String) {
        defaults.set(try? JSONEncoder().encode(value), forKey: key)
    }

    private func load<T: Decodable>(_ type: T.Type, forKey key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
}
