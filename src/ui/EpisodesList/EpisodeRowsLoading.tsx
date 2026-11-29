import styles from '@/ui/PageLoading/PageLoading.module.css';
import rowStyles from './EpisodeRow.module.css';

const rows = Array.from({ length: 6 }, (_, index) => index);

export function EpisodeRowsLoading() {
  return (
    <ul aria-hidden="true">
      {rows.map((row) => (
        <li className={rowStyles.row} key={row}>
          <div className={rowStyles.date}>
            <span className={rowStyles.month}>
              <span className={`${styles.bar} ${styles.month}`} />
            </span>
            <span className={rowStyles.day}>
              <span className={`${styles.bar} ${styles.day}`} />
            </span>
          </div>
          <div className={rowStyles.text}>
            <div className={rowStyles.title}>
              <span className={`${styles.bar} ${styles.short}`} />
            </div>
            <div className={rowStyles.summary}>
              <span className={styles.bar} />
            </div>
          </div>
          <div className={rowStyles.status}>
            <span className={`${styles.bar} ${styles.duration}`} />
          </div>
          <div className={rowStyles.actions}>
            <span className={styles.star} />
            <span className={rowStyles.queue} />
            <span className={`${rowStyles.play} ${styles.fill}`} />
          </div>
        </li>
      ))}
    </ul>
  );
}
