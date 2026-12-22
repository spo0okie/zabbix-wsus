<?php

namespace wsuslive\arms;

use app\components\integrations\IntegrationProvider;
use app\models\base\ArmsModel;
use app\models\Comps;
use yii\helpers\Html;
use Yii;

/** Панель чтения WSUS. В конфигурации url задаёт корень сайта головного сервера. */
class WsusProvider extends IntegrationProvider
{
    /** Название панели в карточке. */
    public function getTitle(): string
    {
        return 'WSUS';
    }

    /** Конфигурация содержит только схему, DNS-имя и необязательный порт. */
    public function isConfigured(): bool
    {
        return extension_loaded('curl') && preg_match('~^https?://[a-z0-9.-]+(:[0-9]+)?/?$~iD', $this->config['url'] ?? '');
    }

    /** Панель доступна только в карточке Windows. */
    public function appliesTo(ArmsModel $model): bool
    {
        return $model instanceof Comps && $model->isWindows;
    }

    /** Идентификатор карточки нужен из-за ссылки на подробности внутри кэшированного HTML. */
    public function binding(ArmsModel $model): ?string
    {
        if (!$this->appliesTo($model) || !trim((string)$model->name) || !trim((string)$model->fqdn)) return null;
        // Клон из песочницы может иметь тот же FQDN, что и основной ПК.
        if (!empty($model->sandbox_id)) return null;
        return $this->config['url'].'|'.$model->fqdn.'|'.$model->id;
    }

    /** Подробности запрашивает только кнопка в сводке. */
    public function panels(ArmsModel $model): array
    {
        return ['summary' => ['ttl' => 0], 'details' => ['ttl' => 0, 'auto' => false]];
    }

    /** Один запрос без переходов. Возвращает код, тело и адрес из Location. */
    protected function request(string $url): array
    {
        $curl = curl_init($url);
        curl_setopt_array($curl, [
            CURLOPT_RETURNTRANSFER => true,
            CURLOPT_FOLLOWLOCATION => false,
            CURLOPT_TIMEOUT => max(1, $this->timeout()),
            CURLOPT_PROTOCOLS => CURLPROTO_HTTP | CURLPROTO_HTTPS,
        ]);
        $body = curl_exec($curl);
        if ($body === false) throw new \RuntimeException(curl_error($curl));
        return [curl_getinfo($curl, CURLINFO_RESPONSE_CODE), $body, curl_getinfo($curl, CURLINFO_REDIRECT_URL)];
    }

    /** Менять разрешено только имя узла внутри доверенной зоны. */
    private function replica(string $url, string $location): ?string
    {
        $origin = parse_url($url);
        $head = $origin['host'];
        // По умолчанию доверяем только зоне головного сервера.
        $host = strtolower((string)parse_url($location, PHP_URL_HOST));
        $zone = strtolower($this->config['zone'] ?? (strstr($head, '.') ?: ''));
        $zone = ltrim($zone, '.');
        if (filter_var($host, FILTER_VALIDATE_IP) || !$zone || !str_contains($zone, '.') || !str_ends_with($host, '.'.$zone)
            || !filter_var($host, FILTER_VALIDATE_DOMAIN, FILTER_FLAG_HOSTNAME)
            || !strcasecmp($head, $host)) return null;

        // Пересобираем URL из исходного запроса. Отбрасываем подмену порта, пути или параметров.
        $port = $origin['port'] ?? null;
        $defaultPort = $origin['scheme'] === 'https' ? 443 : 80;
        $target = $origin['scheme'].'://'.$host.($port && $port !== $defaultPort ? ':'.$port : '')
            .$origin['path'].'?'.$origin['query'];
        return strcasecmp($target, $location) === 0 ? $target : null;
    }

    /** Проверяет структуру ответа и соответствие счётчиков строкам таблицы. */
    private function valid(array $data, string $host, bool $details): bool
    {
        if (strcasecmp($data['host'] ?? '', $host)) return false;
        $date = \DateTimeImmutable::createFromFormat('!Y-m-d\TH:i:s\Z', $data['lastReportedUtc'] ?? '');
        if (!$date || $date->format('Y-m-d\TH:i:s\Z') !== $data['lastReportedUtc']) return false;
        foreach (['pending','failed','reboot','unknown'] as $key) {
            if (!is_int($data[$key] ?? null) || $data[$key] < 0) return false;
        }
        if ($data['failed'] > $data['pending']) return false;
        if (!$details) return true;
        if (!is_array($data['updates'] ?? null) || !array_is_list($data['updates'])) return false;
        $reboot = $failed = 0;
        $ids = [];
        foreach ($data['updates'] as $row) {
            if (!is_string($row['id'] ?? null) || !$row['id'] || isset($ids[$row['id']])
                || !is_string($row['title'] ?? null) || !is_array($row['kb'] ?? null)
                || !isset(self::STATES[$row['state'] ?? ''])) return false;
            foreach ($row['kb'] as $kb) if (!is_string($kb)) return false;
            $ids[$row['id']] = true;
            if ($row['state'] === 'Failed') $failed++;
            if ($row['state'] === 'InstalledPendingReboot') $reboot++;
        }
        return $failed === $data['failed'] && $reboot === $data['reboot']
            && count($ids) - $reboot === $data['pending'];
    }

    public const STATES = [
        'Failed' => 'Ошибка установки',
        'Downloaded' => 'Скачано',
        'NotInstalled' => 'Не установлено',
        'InstalledPendingReboot' => 'Установлено, нужна перезагрузка',
    ];

    /** Возвращает безопасную ошибку, которую нельзя сохранять как свежий отчёт. */
    private function error(string $message): string
    {
        $this->cacheable = false;
        return Html::tag('span', Html::encode($message), ['class' => 'text-secondary wsus-error']);
    }

    /** Получает один снимок данных для всей панели через сервер ARMS. */
    public function renderPanel(string $panelId, ArmsModel $model): string
    {
        if (!empty($model->sandbox_id)) return $this->error('Для песочницы привязка WSUS по имени неоднозначна');
        if (!$this->binding($model)) return $this->error('Не указано имя компьютера');
        $details = $panelId === 'details';
        $this->cacheable = !$details;
        $host = $model->fqdn;
        $url = rtrim($this->config['url'], '/').'/wsus-live/updates.ashx?host='.rawurlencode($host)
            .($details ? '&details=1' : '');
        $redirected = false;
        try {
            [$status, $body, $location] = $this->request($url);
            if ($status === 302) {
                $target = $this->replica($url, (string)$location);
                if (!$target) return $this->error('Недопустимый адрес реплики WSUS');
                $redirected = true;
                [$status, $body] = $this->request($target);
                if ($status === 302) return $this->error('Повторное перенаправление WSUS');
            }
            $data = json_decode($body, true, 16, JSON_THROW_ON_ERROR);
            if ($status !== 200) {
                return $this->error(match ([$status, $data['error'] ?? null]) {
                    [404, 'not_found'] => 'ПК не найден в WSUS',
                    [409, 'duplicate'] => 'Несколько записей ПК в WSUS',
                    [403, 'forbidden'] => 'Нет доступа к WSUS',
                    [503, 'no_report'] => 'Ещё нет отчёта компьютера',
                    default => 'WSUS недоступен',
                });
            }
            if (!is_array($data) || !$this->valid($data, $host, $details)) {
                return $this->error('Некорректный отчёт WSUS');
            }
        } catch (\Throwable $e) {
            Yii::warning($e->getMessage(), __METHOD__);
            return $this->error($redirected ? 'Реплика WSUS недоступна' : 'WSUS недоступен');
        }
        if ($details) {
            // Ошибки выводим первыми, сохраняя исходный порядок остальных строк.
            usort($data['updates'], static fn($a, $b) => ($b['state'] === 'Failed') <=> ($a['state'] === 'Failed'));
        }
        return $this->renderView('panel', compact('model', 'data', 'details'));
    }

    /** Представления внешнего провайдера расположены рядом с классом. */
    public function renderView(string $view, array $params = []): string
    {
        return Yii::$app->view->renderFile(__DIR__.'/views/'.$view.'.php',
            $params + ['provider' => $this, 'compact' => $this->compact]);
    }
}
